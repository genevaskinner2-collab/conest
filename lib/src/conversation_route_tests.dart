part of 'messenger_controller.dart';

final class _ProbeWaiter {
  _ProbeWaiter(this.peer);
  final ContactRecord peer;
  final answer = Completer<void>();
}

final class _RouteTests {
  final waiters = <String, _ProbeWaiter>{};
  final reports = <String, ({ContactRecord peer, RouteTestReport report})>{};

  void retire() {
    reports.clear();
    for (final waiter in waiters.values) {
      waiter.answer.complete();
    }
    waiters.clear();
  }
}

extension _ContactRouteTests on MessengerController {
  bool _probeContactCurrent(ContactRecord peer) {
    if (_disposed || !conestActive) return false;
    final live = _indexedContactByDeviceId(peer.deviceId);
    return live != null && live.canSendOutbound && peer.sameRecipientAs(live);
  }

  bool _probeCurrent(Object owner, ContactRecord peer) =>
      identical(_directInboxOwner, owner) && _probeContactCurrent(peer);

  void _cancelProbe(String id, _ProbeWaiter waiter) {
    if (!identical(_routeTests.waiters[id], waiter)) return;
    _routeTests.waiters.remove(id);
    _routeEvidence.finishProbe(waiter.peer.deviceId, id);
  }

  /// Asks [contact] what its app can do (at most once a minute): a list
  /// sent while this device could not be reached may have been lost.
  /// True while an answer may still come.
  bool _requestCapabilities(ContactRecord contact) {
    if (!_probeContactCurrent(contact)) return false;
    final current = _indexedContactByDeviceId(contact.deviceId)!;
    final action = _routeEvidence.capabilities(
      current.deviceId,
      _now().microsecondsSinceEpoch,
    );
    if (action != CapabilityRequest.send) {
      return action == CapabilityRequest.pending;
    }
    unawaited(
      _sendReciprocalContactExchange(
        current,
        recipientKnowsIdentity: true,
        requestPeerCapabilities: true,
      ).catchError((Object error) {
        appendDebugLog('Asking ${current.alias} what it can do failed: $error');
        return false;
      }),
    );
    return true;
  }

  /// Sends a small probe on each route to [contact] in turn and times the
  /// answer. A route that takes probes but never answers goes last for
  /// messages (as one that loses messages does); one that answers moves up.
  Future<RouteTestReport> _measureRoutes(
    ContactRecord contact,
    Duration replyTimeout,
  ) async {
    final owner = _directInboxOwner;
    final current = _indexedContactByDeviceId(contact.deviceId);
    if (current == null ||
        !_probeContactCurrent(contact) ||
        !canTestRoutes(current)) {
      throw StateError(
        '${contact.alias} cannot answer route tests yet (their app needs an '
        'update).',
      );
    }
    void checkOwner() {
      if (!_probeCurrent(owner, current)) {
        throw StateError('Route test retired.');
      }
    }

    final me = _requireIdentity();
    final used = <String>{};
    // One route of each kind: one LAN address answers for the others.
    final usedKinds = <TransportKind>{};
    final usedLegacyKinds = <PeerRouteKind>{};
    final probes =
        <({_DeliveryRoute route, Stopwatch clock, Future<Duration?> answer})>[];
    for (var index = 0; index < 8; index++) {
      checkOwner();
      final probeId = _randomId('rprobe');
      if (!_routeEvidence.startProbe(current.deviceId, probeId)) break;
      final waiter = _ProbeWaiter(current);
      _routeTests.waiters[probeId] = waiter;
      final RelayEnvelope envelope;
      try {
        envelope = await _crypto.encryptPayloadEnvelope(
          kind: 'route_probe',
          messageId: probeId,
          conversationId: _crypto.conversationIdFor(current.deviceId),
          senderAccountId: me.accountId,
          senderDeviceId: me.deviceId,
          recipientDeviceId: current.deviceId,
          contact: current,
          plaintext: jsonEncode({'probeId': probeId}),
          createdAt: _now().toUtc(),
        );
        checkOwner();
      } catch (_) {
        _cancelProbe(probeId, waiter);
        rethrow;
      }
      final clock = Stopwatch()..start();
      final _DeliveryRoute route;
      try {
        route = await _deliverToContact(
          contact: current,
          recipientDeviceId: current.deviceId,
          envelope: envelope,
          background: true,
          allowForwarding: false,
          excludeRouteKeys: used,
          allowedUnifiedKinds: {
            for (final kind in TransportKind.values)
              if (!usedKinds.contains(kind)) kind,
          },
          skipLegacyKinds: usedLegacyKinds,
          extraCopy: true,
        );
      } catch (_) {
        _cancelProbe(probeId, waiter);
        break; // No route left.
      }
      checkOwner();
      if (!used.add(route.routeKey)) {
        _cancelProbe(probeId, waiter);
        break;
      }
      usedKinds.add(route.transportKind);
      if (route.endpoint?.kind case final kind?) usedLegacyKinds.add(kind);
      probes.add((
        route: route,
        clock: clock,
        answer: waiter.answer.future
            .then<Duration?>((_) => clock.elapsed)
            .timeout(replyTimeout, onTimeout: () => null)
            .whenComplete(() => _cancelProbe(probeId, waiter)),
      ));
    }
    final answers = await Future.wait([
      for (final probe in probes) probe.answer,
    ]);
    checkOwner();
    final results = <RouteTestResult>[];
    final now = _now().toUtc();
    for (var index = 0; index < probes.length; index++) {
      final route = probes[index].route;
      final roundTrip = answers[index];
      final stored = route.path == TransportPathKind.storeForward;
      results.add(
        RouteTestResult(
          label: route.label,
          route: route.messageRoute,
          roundTrip: roundTrip,
          stored: stored && roundTrip == null,
        ),
      );
      if (roundTrip != null) {
        _routeEvidence.probe(
          current.deviceId,
          route.routeKey,
          now.microsecondsSinceEpoch,
          answered: true,
        );
        if (route.endpoint == null) {
          _transportRegistry?.noteRoundTrip(
            current.deviceId,
            route.transportKind,
            roundTrip,
          );
        }
      } else if (!stored &&
          !route.forwarded &&
          !MessengerController._radioKinds.contains(route.transportKind)) {
        // (A radio may answer later than the test waits.)
        // Took the probe, never answered: suspect at once.
        _routeEvidence.probe(
          current.deviceId,
          route.routeKey,
          now.microsecondsSinceEpoch,
          answered: false,
        );
      }
    }
    if (results.any((result) => result.answered)) {
      _reachability.noteTwoWaySuccess(current.deviceId);
    }
    final report = RouteTestReport(measuredAt: now, results: results);
    _routeTests.reports.remove(current.deviceId);
    while (_routeTests.reports.length >= 256) {
      _routeTests.reports.remove(_routeTests.reports.keys.first);
    }
    _routeTests.reports[current.deviceId] = (peer: current, report: report);
    notifyListeners();
    return report;
  }

  /// A contact's probe: answered with the route it came by, within a bound.
  Future<void> _handleRouteProbe(RelayEnvelope envelope) async {
    final contact = _contactByDeviceId(envelope.senderDeviceId);
    if (contact == null ||
        !contact.canSendOutbound ||
        contact.accountId != envelope.senderAccountId ||
        envelope.conversationId !=
            _crypto.conversationIdFor(contact.deviceId)) {
      return;
    }
    final owner = _directInboxOwner;
    if (!_probeCurrent(owner, contact) ||
        !_routeEvidence.allowReply(
          contact.deviceId,
          _now().microsecondsSinceEpoch,
          commit: false,
        )) {
      return;
    }
    final decoded = jsonDecode(
      await _crypto.decryptMessage(contact: contact, envelope: envelope),
    );
    if (decoded is! Map<String, dynamic> ||
        decoded['probeId'] != envelope.messageId) {
      return;
    }
    final now = _now().toUtc();
    if (!_probeCurrent(owner, contact) ||
        !_routeEvidence.allowReply(
          contact.deviceId,
          now.microsecondsSinceEpoch,
          commit: true,
        )) {
      return;
    }
    final me = _requireIdentity();
    final reply = await _crypto.encryptPayloadEnvelope(
      kind: 'route_probe_reply',
      messageId: _randomId('rprobe-reply'),
      conversationId: envelope.conversationId,
      senderAccountId: me.accountId,
      senderDeviceId: me.deviceId,
      recipientDeviceId: contact.deviceId,
      contact: contact,
      plaintext: jsonEncode({
        'probeId': envelope.messageId,
        if (_ingressRoute case final route?) 'arrivedBy': route.name,
      }),
      createdAt: now,
      acknowledgedMessageId: envelope.messageId,
    );
    if (!_probeCurrent(owner, contact)) return;
    // Not awaited: a slow way back must not hold up what else came in.
    unawaited(
      _deliverToContact(
        contact: contact,
        recipientDeviceId: contact.deviceId,
        envelope: reply,
        background: true,
        allowForwarding: false,
      ).then<void>((_) {}, onError: (_) {}),
    );
  }

  Future<void> _handleRouteProbeReply(RelayEnvelope envelope) async {
    final contact = _contactByDeviceId(envelope.senderDeviceId);
    if (contact == null ||
        contact.accountId != envelope.senderAccountId ||
        envelope.conversationId !=
            _crypto.conversationIdFor(contact.deviceId)) {
      return;
    }
    final probeId = envelope.acknowledgedMessageId;
    if (probeId == null) return;
    final owner = _directInboxOwner;
    final waiter = _routeTests.waiters[probeId];
    if (waiter == null ||
        !_probeCurrent(owner, waiter.peer) ||
        !_routeEvidence.matchesProbe(contact.deviceId, probeId)) {
      return;
    }
    final decoded = jsonDecode(
      await _crypto.decryptMessage(contact: contact, envelope: envelope),
    );
    if (decoded is! Map<String, dynamic> || decoded['probeId'] != probeId) {
      return;
    }
    if (!identical(waiter, _routeTests.waiters[probeId]) ||
        !_probeCurrent(owner, waiter.peer) ||
        !_routeEvidence.finishProbe(contact.deviceId, probeId)) {
      return;
    }
    _routeTests.waiters.remove(probeId);
    waiter.answer.complete();
    _reachability.noteTwoWaySuccess(contact.deviceId);
  }
}
