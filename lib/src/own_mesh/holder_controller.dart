part of '../messenger_controller.dart';

/// A temporary reply hint. A known sibling remains tied to the exact
/// link and choice under which the endpoint was observed.
typedef _ForwardReturnPath = (
  String,
  DateTime, {
  String recipient,
  WeakReference<_HistoryLink>? link,
  WeakReference<PrivateHolderSettings>? choice,
});

typedef _HolderOffer = ({
  ContactRecord peer,
  Set<TransportKind> routes,
  bool Function()? membership,
  Map<TransportKind, TransportRegistration>? registrations,
});

extension _PrivateHolderRouting on MessengerController {
  static int _carrierBit(TransportKind kind) => switch (kind) {
    TransportKind.xmpp => HolderPlan.xmpp,
    TransportKind.matrix => HolderPlan.matrix,
    TransportKind.deltaChat => HolderPlan.email,
    _ => 0,
  };

  /// Plan the entire bounded sibling list in one call. Only one candidate
  /// moves ahead of ordinary consenting contacts. Missing or retired routes
  /// do not count as one of the three allowed external attempts.
  Iterable<_HolderOffer> _preferredHolders(
    ContactRecord target,
    Set<TransportKind> Function(ContactRecord) routesFor,
  ) sync* {
    final available = _forwardersFor(target);
    final siblings = <_HolderOffer>[];
    final registrations = <TransportKind, TransportRegistration>{};
    final scores = <String, RouteScore>{};
    final now = _now();
    for (final peer in available) {
      if (!peer.ownDevice) continue;
      final member = _forwardPermission(peer);
      if (member == null) continue;
      // The signed list has at most 16 members, including this device.
      if (siblings.length == HolderPlan.capacity) {
        siblings.clear();
        break;
      }
      siblings.add((
        peer: peer,
        routes: routesFor(peer),
        membership: member,
        registrations: registrations,
      ));
      final id = peer.deviceId;
      final report = _ownReach[id];
      final seconds = report?.$2[target.deviceId];
      if (report != null &&
          seconds != null &&
          seconds >= 0 &&
          !report.$1.isAfter(now)) {
        scores[id] = RouteScore(
          heardAgo: now.difference(report.$1) + Duration(seconds: seconds),
          rttMs: _transportRegistry?.statsFor(id, TransportKind.iroh)?.rttMs,
        );
      }
    }

    final offers = <ContactRecord, _HolderOffer>{};
    _HolderOffer? preferred;
    if (siblings.isNotEmpty) {
      // Preserve the established RTT and target-specific tie break. The
      // planner handles freshness, failed paths and explicit relay choices.
      final ranked = scores.length > 1
          ? rankGateways(target.deviceId, scores)
          : scores.keys.toList();
      final ranks = {for (var i = 0; i < ranked.length; i++) ranked[i]: i};
      var busy = 0;
      for (final kind in PrivateHolderSettings.supported) {
        if (!siblings.any((row) => row.peer.carrierAddress(kind) != null)) {
          continue;
        }
        // Observe each local registration once. A send requires a separate
        // live turn below, scoped to the exact target and sibling.
        final observed = _privateCarrierTurn(kind, () => true);
        if (observed == null) continue;
        registrations[kind] = observed.registration;
        observed.cancel();
        if (_limiters.peek(_snapshot, kind)?.nearLimit ?? true) {
          busy |= _carrierBit(kind);
        }
      }
      final candidates = <HolderCandidate>[];
      for (final row in siblings) {
        final peer = row.peer;
        var reachable = 0;
        var policy = 0;
        var enabled = 0;
        var relay = 0;
        for (final kind in registrations.keys) {
          final bit = _carrierBit(kind);
          if (peer.carrierAddress(kind) != null) reachable |= bit;
          if (row.routes.contains(kind)) policy |= bit;
          final mode = _privateRouteMode(peer, kind);
          if (mode == PrivateHolderMode.off) continue;
          enabled |= bit;
          if (mode == PrivateHolderMode.relay) relay |= bit;
        }
        candidates.add(
          HolderCandidate(
            reachable: reachable,
            policy: policy,
            enabled: enabled,
            relay: relay,
            busy: busy,
            otherRoute: row.routes.any((kind) => !kind.isCarrier),
            failing: _transportRegistry?.failingToReach(peer.deviceId) ?? false,
            gatewayRank: ranks[peer.deviceId] ?? 0,
            heardAgo: scores[peer.deviceId]?.heardAgo,
          ),
        );
      }
      final plan = HolderPlan.select(candidates);
      for (var index = 0; index < siblings.length; index++) {
        final row = siblings[index];
        final mask = plan.carriers(index);
        row.routes.removeWhere(
          (kind) => kind.isCarrier && mask & _carrierBit(kind) == 0,
        );
        if (row.routes.isEmpty) continue;
        offers[row.peer] = row;
        if (plan.first == index) preferred = row;
      }
    }
    if (preferred != null) yield preferred;
    for (final peer in available) {
      if (peer.ownDevice) {
        final row = offers[peer];
        if (row != null && peer.deviceId != preferred?.peer.deviceId) {
          yield row;
        }
      } else {
        yield (
          peer: peer,
          routes: routesFor(peer),
          membership: null,
          registrations: null,
        );
      }
    }
  }

  /// A detached route must not inherit the authorization of a later
  /// pairing or use a new set of addresses after encryption.
  bool _sameForwardContact(ContactRecord original, {bool holder = false}) {
    final live = _contactByDeviceId(original.deviceId);
    return live != null &&
        live.canSendOutbound &&
        !live.isArchived &&
        original.sameRecipientAs(live) &&
        original.pairingRequestId == live.pairingRequestId &&
        original.irohEndpointId == live.irohEndpointId &&
        identical(original.routing, live.routing) &&
        original.peerContentRefusals == live.peerContentRefusals &&
        (!holder ||
            live.featureCapabilities.contains(
              ApplicationCapability.forwardForContactsV1,
            ));
  }

  String _returnRecipient(ContactRecord contact) => _historyStamp([
    'forward-return-v1',
    contact.deviceId,
    contact.accountId,
    contact.accountKeyBase64,
    contact.accountAnchorDeviceId,
    contact.trustedAt.microsecondsSinceEpoch,
    contact.pairingRequestId,
    contact.revivedAt?.microsecondsSinceEpoch,
    contact.publicKeyBase64,
    contact.signingPublicKeyBase64,
    contact.ownDevice,
  ]);

  /// The inner recipient is authenticated separately from the Iroh hop.
  /// If the hop was a sibling, losing its certificate or withdrawing its
  /// choice must not turn it into an unrestricted external endpoint.
  bool Function()? _prepareForwardReturn(
    ContactRecord sender,
    String accountId,
    String endpoint,
  ) {
    final owner = _forwards;
    final session = _contactApprovalOwner;
    if (session == null ||
        !sender.canSendOutbound ||
        sender.accountId != accountId ||
        !MessengerController._irohEndpointPattern.hasMatch(endpoint)) {
      return null;
    }
    final sibling = ownDevices
        .where((peer) => peer.irohEndpointId == endpoint)
        .firstOrNull;
    final choice = sibling?.routing.privateHolder;
    final permit = sibling == null ? null : _forwardPermission(sibling);
    final epoch = sibling == null ? null : _historyPeerEpochs[sibling.deviceId];
    if (sibling != null &&
        (permit == null || choice?.permitsUnscoped != true || epoch == null)) {
      return null;
    }
    final recipient = _returnRecipient(sender);
    return () {
      if (_disposed ||
          !identical(session, _contactApprovalOwner) ||
          !identical(owner, _forwards) ||
          !_sameForwardContact(sender) ||
          (permit != null && !permit())) {
        return false;
      }
      final path = (
        endpoint,
        _now().add(MessengerController._forwardLifetime),
        recipient: recipient,
        link: epoch == null ? null : WeakReference(epoch),
        choice: choice == null ? null : WeakReference(choice),
      );
      if (!_returnLinkCurrent(path)) return false;
      _forwardReturnPaths[sender.deviceId] = path;
      return true;
    };
  }

  bool _returnLinkCurrent(_ForwardReturnPath path) {
    ContactRecord? sibling;
    for (final peer in ownDevices) {
      if (peer.irohEndpointId != path.$1) continue;
      if (sibling != null) return false;
      sibling = peer;
    }
    if (sibling == null) return path.link == null;
    return path.link != null &&
        _historyPeerCurrent(sibling.deviceId, path.link!.target) &&
        identical(path.choice?.target, sibling.routing.privateHolder);
  }

  /// A v1 request carries an already sealed direct envelope. The outer
  /// transport also has to allow the content of that envelope. Each holder
  /// uses its existing local registration and account limiter.
  Future<_DeliveryRoute?> _deliverViaForwarders(
    ContactRecord recipient,
    RelayEnvelope envelope, {
    bool background = false,
    _TextSend? textSend,
    void Function()? beforeHandoff,
  }) async {
    final owner = _forwards;
    final global = identity?.connectivity;
    if (!MessengerController._forwardableKinds.contains(envelope.kind) ||
        global == null ||
        !global.onlineEnabled ||
        !recipient.routing.onlineEnabled ||
        envelope.recipientDeviceId != recipient.deviceId ||
        envelope.senderDeviceId != identity?.deviceId ||
        envelope.senderAccountId != identity?.accountId) {
      return null;
    }
    final content = contentClassOfEnvelope(envelope.kind);
    bool automatic(TransportPolicy? policy) =>
        policy == TransportPolicy.automatic ||
        policy == TransportPolicy.preferred;

    bool targetCurrent() =>
        identical(owner, _forwards) &&
        identical(global, identity?.connectivity) &&
        !_historyInactive &&
        conestActive &&
        _sameForwardContact(recipient) &&
        _forwardDestinationAllowed(recipient.deviceId);

    void requireTarget() {
      beforeHandoff?.call();
      if (!targetCurrent()) {
        throw const TransportSendCancelled('Forward recipient retired.');
      }
    }

    final targetPolicy = _contentPolicies(recipient, content);
    // V1 carries no per-hop refusal map. Even a holder that knows the
    // target independently must never be asked to bypass a disabled route
    // set. Check before advancing a lazy session or revealing the target.
    if (!automatic(targetPolicy[TransportKind.iroh]) &&
        !automatic(targetPolicy[TransportKind.conestRelay])) {
      return null;
    }
    requireTarget();
    // Defer this until at least one eligible holder or return path exists.
    // A failed dial may advance the session while we try another holder.
    // Both paths must nevertheless carry the same sealed bytes.
    Future<(RelayEnvelope, Map<String, dynamic>)?> prepare() async {
      const limit = MessengerController._maxForwardEnvelopeBytes;
      if (envelope.lazy != null &&
          utf8.encode(jsonEncode(envelope.toJson())).length > limit) {
        return null;
      }
      final sealed = await envelope.sealed();
      requireTarget();
      if (sealed.lazy != null ||
          sealed.protocolVersion != envelope.protocolVersion ||
          sealed.kind != envelope.kind ||
          sealed.messageId != envelope.messageId ||
          sealed.conversationId != envelope.conversationId ||
          sealed.acknowledgedMessageId != envelope.acknowledgedMessageId ||
          sealed.createdAt != envelope.createdAt ||
          sealed.senderAccountId != envelope.senderAccountId ||
          sealed.senderDeviceId != envelope.senderDeviceId ||
          sealed.recipientDeviceId != recipient.deviceId) {
        return null;
      }
      final inner = sealed.toJson();
      return utf8.encode(jsonEncode(inner)).length <= limit
          ? (sealed, inner)
          : null;
    }

    late final prepared = prepare();
    final me = _requireIdentity();
    final hints = _forwardHintsFor(recipient);
    if (!automatic(targetPolicy[TransportKind.iroh])) {
      hints.remove('iroh');
      hints.remove('direct');
    }
    if (!automatic(targetPolicy[TransportKind.conestRelay])) {
      hints.remove('routes');
    }

    Set<TransportKind> routesFor(ContactRecord peer) => {
      for (final entry in _contentPolicies(peer, content).entries)
        if (automatic(entry.value) &&
            automatic(targetPolicy[entry.key]) &&
            (!peer.ownDevice ||
                peer.routing.privateHolder.permitsUnscoped ||
                entry.key.isCarrier))
          entry.key,
    };

    var tried = 0;
    for (final row in _preferredHolders(recipient, routesFor)) {
      if (tried == 3) break;
      requireTarget();
      final forwarder = row.peer;
      final member = row.membership;
      final allowed = row.routes;
      if (allowed.isEmpty || (forwarder.ownDevice && member == null)) continue;
      bool holderCurrent() =>
          _sameForwardContact(forwarder, holder: true) &&
          (member?.call() ?? true);
      void requireHolder() {
        requireTarget();
        if (!holderCurrent()) {
          throw const TransportSendCancelled('Forward holder retired.');
        }
      }

      // Private sibling requests can only use an account that is already
      // registered for this device. Existing LAN/Iroh/relay fallback is
      // independent of account availability. Never spend the account's
      // turn here, since the adapter paces each frame itself.
      final holderCarriers = member == null
          ? null
          : <TransportKind, HolderTurn>{};
      try {
        requireHolder();
        if (holderCarriers != null) {
          for (final kind in allowed) {
            if (!kind.isCarrier ||
                !identical(
                  row.registrations?[kind],
                  _transportRegistry?.registrationFor(
                    defaultTransportInstance(kind),
                  ),
                ) ||
                forwarder.carrierAddress(kind) == null ||
                _privateRouteMode(forwarder, kind) == PrivateHolderMode.off) {
              continue;
            }
            final address = forwarder.carrierAddress(kind);
            final pin = _privateCarrierTurn(
              kind,
              () =>
                  targetCurrent() &&
                  holderCurrent() &&
                  address ==
                      _contactByDeviceId(
                        forwarder.deviceId,
                      )?.carrierAddress(kind),
              privateRoute: (
                peer: forwarder.deviceId,
                recipient: recipient.deviceId,
                choice: forwarder.routing.privateHolder,
              ),
            );
            if (pin != null) holderCarriers[kind] = pin;
          }
          allowed.removeWhere(
            (kind) => kind.isCarrier && !holderCarriers.containsKey(kind),
          );
          if (allowed.isEmpty) continue;
        }
        final payload = await prepared;
        if (payload == null) return null;
        requireHolder();
        tried++;
        final request = await _crypto.encryptPayloadEnvelope(
          kind: 'forward_request',
          messageId: 'fwd-${envelope.messageId}',
          conversationId: _crypto.conversationIdFor(forwarder.deviceId),
          senderAccountId: me.accountId,
          senderDeviceId: me.deviceId,
          recipientDeviceId: forwarder.deviceId,
          contact: forwarder,
          plaintext: jsonEncode({
            'v': 1,
            'to': recipient.deviceId,
            'envelope': payload.$2,
            'hints': hints,
          }),
        );
        requireHolder();
        final route = await _deliverToContact(
          contact: forwarder,
          recipientDeviceId: forwarder.deviceId,
          envelope: request,
          background: background,
          allowForwarding: false,
          allowedUnifiedKinds: allowed,
          holderCarriers: holderCarriers,
          skipLegacyKinds: {
            if (!allowed.contains(TransportKind.lan)) PeerRouteKind.lan,
            if (!allowed.contains(TransportKind.conestRelay)) ...[
              PeerRouteKind.relay,
              PeerRouteKind.directInternet,
            ],
          },
          textSend: textSend,
          beforeHandoff: requireHolder,
        );
        return _DeliveryRoute(
          transportKind: route.transportKind,
          path: route.path,
          label: 'via ${forwarder.alias} (${route.label})',
          routeKey: 'via:${forwarder.deviceId}:${route.routeKey}',
          endpoint: route.endpoint,
          routeOverride: MessageRoute.viaContact,
        );
      } catch (error) {
        // An unavailable holder can still have an eligible replacement.
        requireTarget();
        if (error is! TransportSendCancelled) {
          appendDebugLog(
            'Forwarder ${forwarder.alias} not reached: '
            '${_boundedLogValue(error.toString(), 160)}',
          );
        }
      } finally {
        if (holderCarriers != null) {
          for (final pin in holderCarriers.values) {
            pin.cancel();
          }
        }
      }
    }
    final back = _forwardReturnPaths[recipient.deviceId];
    if (back == null || !automatic(targetPolicy[TransportKind.iroh])) {
      return null;
    }
    if (!_returnLinkCurrent(back) ||
        back.recipient != _returnRecipient(recipient) ||
        !_now().isBefore(back.$2)) {
      _forwardReturnPaths.remove(recipient.deviceId);
      return null;
    }
    final sibling = ownDevices
        .where((peer) => peer.irohEndpointId == back.$1)
        .firstOrNull;
    if (sibling != null && !sibling.routing.privateHolder.permitsUnscoped) {
      return null;
    }
    final permitted = sibling == null ? null : _forwardPermission(sibling);
    if (sibling != null && permitted == null) return null;
    final turn = _transportRegistry?.holderTurn(
      defaultTransportInstance(TransportKind.iroh),
      authorized: () {
        requireTarget();
        return _forwardReturnPaths[recipient.deviceId] == back &&
            _returnLinkCurrent(back) &&
            (permitted?.call() ?? true) &&
            _now().isBefore(back.$2);
      },
    );
    if (turn == null) return null;
    try {
      turn.check();
      final payload = await prepared;
      if (payload == null) return null;
      turn.check();
      final endpoint = back.$1;
      if (await _sendForwarded(
        endpoint: endpoint,
        direct: const [],
        deviceId: 'forwarder:$endpoint',
        inner: payload.$1,
        beforeHandoff: turn.check,
      )) {
        return _DeliveryRoute(
          transportKind: TransportKind.iroh,
          path: TransportPathKind.relayed,
          label: 'back through the contact who passed their message on',
          routeKey: 'via-back:$endpoint',
          routeOverride: MessageRoute.viaContact,
        );
      }
    } finally {
      turn.cancel();
    }
    return null;
  }
}
