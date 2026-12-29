part of 'messenger_controller.dart';

extension _ConversationHeartbeat on MessengerController {
  HeartbeatPlan _heartbeatPlan(IdentityRecord me) => HeartbeatPlan(
    cold: _cold.active,
    android: Platform.isAndroid,
    foreground: _appInForeground,
    runtime: me.androidBackgroundRuntimeEnabled,
    calls: me.androidBackgroundCallsEnabled,
  );

  bool _shouldRunAutomaticHeartbeats(IdentityRecord me) =>
      _heartbeatPlan(me).automatic;

  bool _heartbeatDue(
    HeartbeatPlan policy,
    ContactRecord peer,
    ContactReachabilityRecord? record,
    int now,
    Duration interval, {
    bool force = false,
    bool resume = false,
  }) {
    final success = record?.lastTwoWaySuccessAt;
    final attempt = record?.lastHeartbeatAttemptAt;
    return policy.due(
      sendable: peer.canSendOutbound,
      busy: _heartbeatFlights.containsKey(peer.deviceId),
      force: force,
      resume: resume,
      interval: interval.inMicroseconds,
      success: success == null ? null : now - success.microsecondsSinceEpoch,
      attempt: attempt == null ? null : now - attempt.microsecondsSinceEpoch,
    );
  }

  Future<_HeartbeatPassResult> _runHeartbeatPass({bool force = false}) async {
    const empty = _HeartbeatPassResult(sentCount: 0, changed: false);
    final me = identity;
    final owner = appModeOwner;
    if (me == null || !_composeOwner(owner, me) || !conestActive) return empty;
    final turn = _MailboxTurn(this, me);
    var policy = _heartbeatPlan(me);
    if (!force && !policy.automatic) return empty;
    var sent = 0;
    var changed = false;
    // The automatic cadence and any borrowed input map are valid only
    // until the next handoff. Re-read them after every await.
    ContactReachabilityRecord? Function(String)? lookup;
    var at = _now().microsecondsSinceEpoch;
    var interval = force
        ? Duration.zero
        : _heartbeatIntervalForCurrentRuntime(me);
    for (final target in contacts) {
      if (!force) lookup ??= _reachability.synchronousLookup();
      final id = target.deviceId;
      if (!_heartbeatDue(
        policy,
        target,
        lookup?.call(id),
        at,
        interval,
        force: force,
      )) {
        continue;
      }
      final peer = _composePeer(target);
      if (peer == null ||
          !peer.canSendOutbound ||
          peer.pairingRequestId != target.pairingRequestId) {
        continue;
      }
      final lease = _heartbeatFlights[id] = Object();
      bool current() =>
          turn.current &&
          _composeOwner(owner, me) &&
          identical(lease, _heartbeatFlights[id]) &&
          (force || _shouldRunAutomaticHeartbeats(identity!));
      lookup = null;
      try {
        final ok = await _sendRouteUpdate(
          peer,
          requestReply: true,
          reason: 'heartbeat',
          stillCurrent: current,
        );
        if (!turn.current || !_composeOwner(owner, me)) return empty;
        if (current() && _composePeer(peer)?.canSendOutbound == true) {
          changed = true;
          if (ok) {
            _reachability.noteAvailablePath(id);
            sent++;
          }
        }
      } finally {
        if (identical(lease, _heartbeatFlights[id])) {
          _heartbeatFlights.remove(id);
        }
      }
      if (!force) {
        policy = _heartbeatPlan(identity!);
        if (!policy.automatic) break;
        at = _now().microsecondsSinceEpoch;
        interval = _heartbeatIntervalForCurrentRuntime(identity!);
      }
    }
    return _HeartbeatPassResult(sentCount: sent, changed: changed);
  }

  Future<void> _resumeHeartbeat(String deviceId) async {
    final me = identity;
    final owner = appModeOwner;
    if (me == null || !_composeOwner(owner, me) || !conestActive) return;
    final contact = _indexedContactByDeviceId(deviceId);
    if (contact == null ||
        !_heartbeatDue(
          _heartbeatPlan(me),
          contact,
          _reachability.recordByDeviceId(deviceId),
          _now().microsecondsSinceEpoch,
          _resumeHeartbeatThreshold,
          resume: true,
        )) {
      return;
    }
    final turn = _MailboxTurn(this, me);
    final network = _routeHealthTracker.generation;
    final lease = _heartbeatFlights[deviceId] = Object();
    PeerEndpoint? selected;
    bool current() {
      if (!turn.current ||
          !_composeOwner(owner, me) ||
          !identical(lease, _heartbeatFlights[deviceId]) ||
          !identical(network, _routeHealthTracker.generation) ||
          !_shouldRunAutomaticHeartbeats(identity!)) {
        return false;
      }
      final live = _composePeer(contact);
      final route = selected;
      return live != null &&
          live.canSendOutbound &&
          live.pairingRequestId == contact.pairingRequestId &&
          (route == null ||
              _routeAllowedByTransports(route, _effectiveTransports(live)) &&
                  _allowsAdvertisedRoute(route));
    }

    try {
      final preferred = _preferredRoutesForContact(contact);
      if (preferred.isNotEmpty) {
        selected = preferred.first;
      } else {
        final effective = _effectiveTransports(contact);
        final checks = await _rankRouteHealthForDelivery([
          for (final route in _candidateRoutesForContact(contact))
            if (_routeAllowedByTransports(route, effective)) route,
        ]);
        if (!current()) return;
        for (final check in checks) {
          if (check.available &&
              _routeHealthTracker.isEligibleNow(check.route)) {
            selected = check.route;
            break;
          }
        }
      }
      if (!current()) return;
      final route = selected;
      if (route == null) {
        _reachability.noteFailure(deviceId);
        await _saveSnapshotSilently(debounce: true);
        return;
      }
      _reachability.noteAvailablePath(deviceId);
      await _rememberLanRoutesForContact(
        deviceId: deviceId,
        routes: route.kind == PeerRouteKind.lan
            ? [route]
            : const <PeerEndpoint>[],
      );
      if (!current()) return;
      final sent = await _sendRouteUpdate(
        contact,
        requestReply: true,
        reason: 'chat_resume',
        routes: [route],
        stillCurrent: current,
      );
      if (sent && current()) {
        _markRuntimeActivity();
        await _saveSnapshotSilently(debounce: true);
      }
    } finally {
      if (identical(lease, _heartbeatFlights[deviceId])) {
        _heartbeatFlights.remove(deviceId);
      }
    }
  }

  void _refreshCarriersIfStale(
    ContactRecord contact,
    Object? carrierDigest, {
    required DateTime? peerSentAt,
    Object? capabilityDigest,
  }) {
    if (!contact.canSendOutbound || !_sameProfileBinding(contact)) return;
    // Legacy peers may name unknown carriers. Retain only bounded scalar
    // digests for comparison across successive profiles.
    final carrier = carrierDigest is String && carrierDigest.length <= 128
        ? carrierDigest
        : null;
    final capabilities =
        capabilityDigest is String && capabilityDigest.length <= 128
        ? capabilityDigest
        : null;
    // A queued heartbeat can predate the profile that just advertised a
    // radio. Asking for it again can transmit before the peer knows us
    // and consume the refresh cooldown. A probe echo carries our own
    // timestamp, and a large backwards jump can be a clock correction.
    bool superseded(CarrierAddress address) =>
        peerSentAt != null &&
        address.at.isAfter(peerSentAt) &&
        address.at.difference(peerSentAt) <=
            MessengerController._clockTolerance;
    final carriersStale =
        carrier != null &&
        carrier !=
            MessengerController._carrierDigest({
              for (final entry in contact.carrierAddresses.entries)
                if (entry.value.value case String address
                    when entry.key != TransportKind.matrix)
                  entry.key.name: address,
            }, contact.matrixAddress);
    final capabilitiesStale =
        capabilities != null &&
        capabilities !=
            MessengerController._capabilityDigest([
              for (final capability in contact.featureCapabilities)
                capability.name,
            ]);
    if (!carriersStale && !capabilitiesStale) return;
    final digest = jsonEncode([carrier, capabilities]);
    final now = _now();
    final last = _carrierRefreshAskedAt[contact.deviceId];
    final action = profileRefresh(
      sendable: contact.canSendOutbound,
      carrier: carriersStale,
      superseded:
          carriersStale && contact.carrierAddresses.values.any(superseded),
      capabilities: capabilitiesStale,
      repeated: _carrierRefreshAskedDigest[contact.deviceId] == digest,
      age: last == null ? null : now.difference(last).inMicroseconds,
    );
    if (action == ProfileRefresh.skip) return;
    _carrierRefreshAskedAt[contact.deviceId] = now;
    _carrierRefreshAskedDigest[contact.deviceId] = digest;
    appendDebugLog(
      action == ProfileRefresh.capabilities
          ? '${contact.alias} updated; asking what it can do.'
          : '${contact.alias} has new routes; asking for them.',
    );
    unawaited(
      _sendReciprocalContactExchange(
        contact,
        recipientKnowsIdentity: true,
        requestPeerCapabilities: true,
        pairingStillCurrent: () =>
            _sameProfileBinding(contact) &&
            _carrierRefreshAskedAt[contact.deviceId] == now,
      ).catchError((Object error) {
        appendDebugLog('Route refresh request failed: $error');
        return false;
      }),
    );
  }

  bool _sameProfileBinding(ContactRecord contact) {
    final peer = _composePeer(contact);
    return peer != null &&
        peer.canSendOutbound &&
        peer.pairingRequestId == contact.pairingRequestId;
  }
}

class _HeartbeatPassResult {
  const _HeartbeatPassResult({required this.sentCount, required this.changed});

  final int sentCount;
  final bool changed;
}
