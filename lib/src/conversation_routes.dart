part of 'messenger_controller.dart';

extension _ConversationRoutes on MessengerController {
  Future<bool> _sendRouteUpdate(
    ContactRecord contact, {
    required bool requestReply,
    String reason = 'rediscovery',
    List<PeerEndpoint>? routes,
    String? probeId,
    DateTime? sentAt,
    bool cableProbeOk = false,
    bool Function()? stillCurrent,
  }) async {
    // Skip the send entirely for non-sendable contacts. _sendRouteUpdate
    // historically bypassed _deliverToContact (which has the same
    // guard) when `routes` was explicit — that's the heartbeat path —
    // so route_updates were leaking out to pendingVerification /
    // archived peers, hitting the relay one-sided and wasting
    // bandwidth + confusing the UI ("we're still in touch" when in
    // fact the peer reset identity).
    if (!contact.canSendOutbound) {
      return false;
    }
    final me = _requireIdentity();
    final owner = appModeOwner;
    final paths = routes == null
        ? null
        : List<PeerEndpoint>.of(routes, growable: false);
    bool current() {
      if (!_composeOwner(owner, me) ||
          !conestActive ||
          stillCurrent?.call() == false) {
        return false;
      }
      final live = _composePeer(contact);
      return live != null &&
          live.canSendOutbound &&
          live.pairingRequestId == contact.pairingRequestId;
    }

    if (!current()) return false;
    final effectiveProbeId =
        probeId ?? (requestReply ? _randomId('probe') : null);
    final effectiveSentAt = (sentAt ?? _now()).toUtc();
    final invite = await _inviteForIdentity(me);
    if (!current()) return false;
    final links = _linksToShareWith(contact);
    final planned = _composePeer(contact)!;
    final refusals = _ownContentRefusalsFor(planned);
    void checkProbe() {
      final live = _composePeer(contact);
      if (!current() ||
          live == null ||
          !_mayShareLinks(contact, links) ||
          ((!identical(planned.routing, live.routing) ||
                  !identical(me.connectivity, identity?.connectivity)) &&
              _ownContentRefusalsFor(live) != refusals)) {
        throw const TransportSendCancelled('Route check retired.');
      }
      if (reason == 'cable_probe' &&
          requestReply &&
          (paths == null ||
              paths.length != 1 ||
              effectiveProbeId == null ||
              _cable?.probeCurrent(
                    effectiveProbeId,
                    contact.deviceId,
                    paths.single,
                  ) !=
                  true)) {
        throw const TransportSendCancelled('Cable probe retired.');
      }
    }

    final routeUpdatePayload = <String, dynamic>{
      'invitePayload': invite.encodePayload(),
      'requestReply': requestReply,
      'reason': reason,
      'sentAt': effectiveSentAt.toIso8601String(),
      // What this device can be reached on besides these routes: a contact
      // holding something else asks for a fresh exchange.
      'carrierDigest': MessengerController._carrierDigest(
        _ownCarrierAddressesFor(contact, me.connectivity),
        _ownMatrixAddressFor(contact, me),
      ),
      // What this build can do: a contact holding an older list (one sent
      // when it could not be reached was lost) asks again.
      'capabilityDigest': MessengerController._capabilityDigest(
        _capabilityNamesFor(contact),
      ),
      // When this account's other devices were last in touch with this
      // one (by day): contacts can tell a device its account lost.
      // Which of this account's other devices this one still counts as
      // confirmed (no dates): contacts can tell a device its account lost.
      'devicesConfirmed': ?_ownDevicesConfirmedReport(),
      // How this device's links to devices the contact also knows fare
      // (its group mates, this account's devices): for its Connections
      // map. Nobody else is named.
      'links': ?links,
      // What not to send this device over which transport (empty: all
      // that each carries).
      'contentRefusals': refusals.toJson(),
      // Cold mode: this device sleeps between looks (minutes, zero: only
      // when asked); a sender then does not keep trying its direct routes.
      if (_cold.active) ...{
        'cold': _snapshot.identity?.connectivity.coldWakeMinutes ?? 15,
        'coldAwake': _coldAwakeNames(),
      },
      ..._localLanDirectHintPayload(contact),
      ..._linkPortsPayload(),
      // A cable probe names the address it goes to, inside the encrypted
      // payload: only that address's owner can say it is its own.
      if (reason == 'cable_probe' && paths != null && paths.length == 1)
        'probedAddress': paths.single.host.split('%').first,
      // The answer to a probe: the address it was sent to is ours.
      if (cableProbeOk) 'cableProbeOk': true,
    };
    if (effectiveProbeId != null) {
      routeUpdatePayload['probeId'] = effectiveProbeId;
    }
    final payload = jsonEncode(routeUpdatePayload);
    final update = await _crypto.encryptPayloadEnvelope(
      kind: 'route_update',
      messageId: _randomId('route'),
      conversationId: 'route-update-${contact.deviceId}',
      senderAccountId: me.accountId,
      senderDeviceId: me.deviceId,
      recipientDeviceId: contact.deviceId,
      contact: contact,
      plaintext: payload,
      // Only the correlation field echoes the requester's clock. The
      // envelope dates this peer's own permissions and availability.
      createdAt: !requestReply && effectiveProbeId != null
          ? _now()
          : effectiveSentAt,
    );
    final key = requestReply && effectiveProbeId != null
        ? _pendingRouteUpdateProbeKey(contact.deviceId, effectiveProbeId)
        : null;
    final token = key != null
        ? _PendingRouteUpdateProbe(contact, reason, effectiveSentAt)
        : null;
    try {
      checkProbe();
      if (key != null && token != null) {
        _pendingRouteUpdateProbes.add(
          key,
          token,
          effectiveSentAt.add(kKnownReachabilityWindow),
        );
      }
      if (paths != null && paths.isNotEmpty) {
        await _deliverAcrossRoutes(
          routes: paths,
          recipientDeviceId: contact.deviceId,
          envelope: update,
          beforeHandoff: checkProbe,
        );
      } else {
        await _deliverToContact(
          contact: contact,
          recipientDeviceId: contact.deviceId,
          envelope: update,
          beforeHandoff: checkProbe,
        );
      }
      if (!current()) return false;
      if (reason == 'heartbeat' || reason == 'chat_resume') {
        _reachability.noteHeartbeatAttempt(
          contact.deviceId,
          at: effectiveSentAt,
        );
      }
      return true;
    } catch (_) {
      if (key != null && token != null) {
        _pendingRouteUpdateProbes.removeIfSame(key, token);
      }
      if (!current()) return false;
      if (reason == 'heartbeat' || reason == 'chat_resume') {
        _reachability.noteHeartbeatAttempt(
          contact.deviceId,
          at: effectiveSentAt,
        );
        _reachability.noteFailure(contact.deviceId);
      }
      return false;
    }
  }

  (String, String) _pendingRouteUpdateProbeKey(
    String deviceId,
    String probeId,
  ) => (deviceId, probeId);

  void _prunePendingRouteUpdateProbes() =>
      _pendingRouteUpdateProbes.prune(_now());

  Future<bool> _handleRouteUpdate(RelayEnvelope envelope) async {
    final owner = appModeOwner;
    final inbox = _directInboxOwner;
    final me = identity;
    if (me == null) return false;
    bool owns() =>
        conestActive &&
        _composeOwner(owner, me) &&
        _directInboxCurrent(inbox, envelope);
    if (!owns()) return false;
    await _receiveRouteUpdate(envelope, owns);
    return owns();
  }

  Future<void> _receiveRouteUpdate(
    RelayEnvelope envelope,
    bool Function() owns,
  ) async {
    final sender = _contactByDeviceId(envelope.senderDeviceId);
    if (sender == null ||
        !sender.canComposeOutbound ||
        sender.accountId != envelope.senderAccountId) {
      return;
    }
    final decodedPayload = await _crypto.decryptMessage(
      contact: sender,
      envelope: envelope,
    );
    String? invitePayload;
    var requestReply = false;
    var reason = 'rediscovery';
    String? probeId;
    DateTime? sentAt;
    Map<String, dynamic>? routePayload;
    try {
      final decoded = jsonDecode(decodedPayload);
      if (decoded is Map<String, dynamic>) {
        routePayload = decoded;
        invitePayload = decoded['invitePayload'] as String?;
        requestReply = decoded['requestReply'] == true;
        reason = decoded['reason'] as String? ?? reason;
        probeId = decoded['probeId'] as String?;
        sentAt = DateTime.tryParse(decoded['sentAt'] as String? ?? '');
      }
    } catch (_) {
      invitePayload = decodedPayload;
    }
    if (invitePayload == null || invitePayload.isEmpty) {
      return;
    }
    final invite = ContactInvite.tryDecodePayload(invitePayload);
    if (invite == null ||
        invite.deviceId != envelope.senderDeviceId ||
        invite.accountId != sender.accountId ||
        invite.publicKeyBase64 != sender.publicKeyBase64) {
      return;
    }
    if (invite.version >= 6 && !await _crypto.verifyContactInvite(invite)) {
      appendDebugLog(
        'Rejected route_update with an invalid ci6 signature from '
        '${sender.deviceId}.',
      );
      return;
    }
    if (!owns()) return;
    final peer = _composePeer(sender);
    if (peer == null || !_invitePinnedTo(invite, peer)) return;
    // Authenticate before using any endpoint field. A late echo can be
    // valid traffic without confirming a current probe or sampling time.
    final pendingKey = !requestReply && probeId != null
        ? _pendingRouteUpdateProbeKey(peer.deviceId, probeId)
        : null;
    final pending = pendingKey == null
        ? null
        : _pendingRouteUpdateProbes.get(pendingKey, _now());
    final live = switch (_ingressRoute?.family) {
      MessageRoute.lanDirect ||
      MessageRoute.internetDirect ||
      MessageRoute.irohDirect ||
      MessageRoute.irohRelay => true,
      _ => false,
    };
    final plan = RouteObservation.decide(
      current:
          peer.canComposeOutbound &&
          peer.pairingRequestId == sender.pairingRequestId &&
          (peer.revivedAt == null ||
              envelope.createdAt.isAfter(peer.revivedAt!)),
      request: requestReply,
      tagged: probeId != null,
      pending: pending != null,
      matched:
          pending != null &&
          pending.matches(peer) &&
          pending.reason == reason &&
          (sentAt == null
              ? (routePayload?['sentAt'] == null)
              : pending.sentAt.isAtSameMomentAs(sentAt)),
      cable: reason == 'cable_probe',
      awaiting:
          reason == 'cable_probe' &&
          pending != null &&
          probeId != null &&
          _cable?.awaitingReply(probeId, sender.deviceId) == true,
      proved: routePayload?['cableProbeOk'] == true,
      live: live,
      heartbeat:
          pending?.reason == 'heartbeat' || pending?.reason == 'chat_resume',
      cablePending: pending?.reason == 'cable_probe',
    );
    if (!plan.accepted) return;
    final echoesOurTime = !requestReply && probeId != null;
    final advertisedAt = echoesOurTime
        ? envelope.createdAt
        : sentAt ?? envelope.createdAt;
    if (routePayload != null) {
      if (plan.learnPorts) {
        _cachePeerLanDirectFromPayload(sender.deviceId, routePayload);
        _cable?.notePorts(sender.deviceId, routePayload['linkPorts']);
      }
      _peerAvailability.observeCold(
        sender.deviceId,
        routePayload['cold'],
        routePayload['coldAwake'],
        advertisedAt,
        _now(),
      );
    }
    _acceptedByTraffic(peer, sentAt: envelope.createdAt);
    _resumeInboundWithoutFileRoute(sender.deviceId);
    _noteOwnDeviceInTouch(sender);
    _applySiblingTouchReport(
      sender,
      routePayload?['devicesConfirmed'],
      sentAt: sentAt ?? envelope.createdAt,
    );
    _applyReportedLinks(
      sender,
      routePayload?['links'],
      sentAt: sentAt ?? envelope.createdAt,
    );
    _applyPeerContentRefusals(
      sender,
      routePayload?['contentRefusals'],
      sentAt: advertisedAt,
    );
    // Route updates are stamped when sent (never queued with an old time);
    // over a live route they arrive within moments. A reply echoes our own
    // time instead, so it says nothing about their clock.
    if (plan.clock) {
      _peerAvailability.observeClock(
        sender.deviceId,
        _now(),
        sentAt ?? envelope.createdAt,
      );
    }
    _reachability.noteAnySignal(
      sender.deviceId,
      at: sentAt ?? envelope.createdAt,
    );
    final lanBefore = peer.lanRouteHints.map((route) => route.routeKey).toSet();
    final current = _composePeer(peer);
    if (!owns() ||
        current == null ||
        !current.canComposeOutbound ||
        current.pairingRequestId != peer.pairingRequestId) {
      return;
    }
    final updated = _profileFromVerifiedInvite(current, invite);
    if (updated == null) return;
    if (!identical(updated, current)) _replaceContactRecord(updated);
    _refreshCarriersIfStale(
      updated,
      routePayload?['carrierDigest'],
      peerSentAt: echoesOurTime ? null : sentAt ?? envelope.createdAt,
      capabilityDigest: routePayload?['capabilityDigest'],
    );
    if (!owns() || _composePeer(updated) == null) return;
    _reachability.ensure(updated.deviceId);
    final replyContact = updated;
    final lanAfter = replyContact.lanRouteHints
        .map((route) => route.routeKey)
        .toSet();
    if (lanAfter.isNotEmpty &&
        (lanAfter.length != lanBefore.length ||
            !lanAfter.containsAll(lanBefore))) {
      unawaited(_probeLanRoutesFor(replyContact, force: true));
    }
    _flushContactSoon(sender.deviceId);
    if (plan.correlated &&
        pending != null &&
        pendingKey != null &&
        probeId != null &&
        identical(pending, _pendingRouteUpdateProbes.get(pendingKey, _now()))) {
      _pendingRouteUpdateProbes.removeIfSame(pendingKey, pending);
      if (plan.proveCable) {
        _cable?.onProbeReply(
          probeId,
          sender.deviceId,
          replyPorts:
              LinkPorts.tryParse(routePayload?['linkPorts']) ??
              const LinkPorts(),
        );
      }
      _reachability.noteProbeReply(
        sender.deviceId,
        heartbeat: plan.heartbeat,
        at: _now(),
      );
      if (plan.heartbeat) _markRuntimeActivity();
    }
    if (plan.reply) {
      // The reply carries this device's LAN routes: make them current. Not
      // awaited: a slow route to the sender must not hold up the rest of
      // the envelope batch.
      final replySentAt = sentAt ?? envelope.createdAt;
      unawaited(
        () async {
          // A cable probe is answered on every address held for the sender
          // first: offline there is no other way back.
          final cableRoutes = reason == 'cable_probe'
              ? _cable?.replyRoutes(sender.deviceId) ?? const <PeerEndpoint>[]
              : const <PeerEndpoint>[];
          final probeOk =
              reason == 'cable_probe' &&
              _ownsProbedAddress(routePayload?['probedAddress']);
          bool active() =>
              owns() &&
              (!probeOk || _ownsProbedAddress(routePayload?['probedAddress']));
          if (cableRoutes.isNotEmpty) {
            await _sendRouteUpdate(
              replyContact,
              requestReply: false,
              reason: reason,
              probeId: probeId,
              sentAt: replySentAt,
              routes: cableRoutes,
              cableProbeOk: probeOk,
              stillCurrent: active,
            ).catchError((Object _) => false);
          }
          if (!active()) return;
          await _refreshLanAddresses(persist: false, advertise: false);
          await _sendRouteUpdate(
            replyContact,
            requestReply: false,
            reason: reason,
            probeId: probeId,
            sentAt: replySentAt,
            cableProbeOk: probeOk,
            stillCurrent: active,
          );
        }().catchError((Object error) {
          appendDebugLog('Route update reply not sent: $error');
        }),
      );
    }
  }

  ContactRecord? _profileFromVerifiedInvite(
    ContactRecord existing,
    ContactInvite invite, {
    List<ApplicationCapability>? featureCapabilities,
    int featureCapabilityVersion = 0,
  }) {
    final routes = prunePeerEndpointsByKind(
      invite.routeHints,
      dropLinkScoped: true,
    );
    final plan = ProfileMerge.decide(
      allowed: !existing.pendingVerification,
      sameIdentity:
          existing.deviceId == invite.deviceId &&
          existing.accountId == invite.accountId &&
          existing.publicKeyBase64 == invite.publicKeyBase64,
      pinned: _invitePinnedTo(invite, existing),
      signed: invite.version >= 6,
      verified: existing.transportIdentityVerifiedAt != null,
      advertised: featureCapabilities != null,
      changed:
          existing.displayName != invite.displayName ||
          invite.bio.isNotEmpty && existing.bio != invite.bio ||
          existing.relayCapable != invite.relayCapable ||
          existing.signingPublicKeyBase64 != invite.signingPublicKeyBase64 ||
          existing.irohEndpointId != invite.irohEndpointId ||
          !listEquals(existing.capabilities, invite.capabilities) ||
          !_sameOrderedHints(existing.routeHints, routes),
      featuresChanged: !listEquals(
        existing.featureCapabilities,
        featureCapabilities,
      ),
      bio: invite.bio.isNotEmpty,
      current: existing.featureCapabilityVersion,
      incoming: featureCapabilityVersion,
    );
    switch (plan.action) {
      case ProfileAction.reject:
        return null;
      case ProfileAction.reverify:
        appendDebugLog(
          'Blocked transport identity rotation for ${existing.alias}. '
          'Explicit verification is required.',
        );
        return null;
      case ProfileAction.reuse:
        return existing;
      case ProfileAction.merge:
        break;
    }
    return existing.copyWith(
      displayName: invite.displayName,
      bio: plan.bio ? invite.bio : existing.bio,
      relayCapable: invite.relayCapable,
      routeHints: routes,
      signingPublicKeyBase64: invite.signingPublicKeyBase64,
      irohEndpointId: invite.irohEndpointId,
      capabilities: invite.capabilities,
      featureCapabilities: plan.features
          ? featureCapabilities
          : existing.featureCapabilities,
      featureCapabilityVersion: plan.features
          ? featureCapabilityVersion
          : existing.featureCapabilityVersion,
      transportIdentityVerifiedAt: plan.verify
          ? _now()
          : existing.transportIdentityVerifiedAt,
    );
  }

  bool _sameOrderedHints(List<PeerEndpoint> a, List<PeerEndpoint> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final left = a[i];
      final right = b[i];
      if (left.kind != right.kind ||
          left.host != right.host ||
          left.port != right.port ||
          left.protocol != right.protocol ||
          left.path != right.path) {
        return false;
      }
    }
    return true;
  }
}

typedef _PendingRouteProbes = PendingRouteProbes<_PendingRouteUpdateProbe>;

final class _PendingRouteUpdateProbe {
  _PendingRouteUpdateProbe(ContactRecord contact, this.reason, this.sentAt)
    : account = contact.accountId,
      device = contact.deviceId,
      pairing = contact.pairingRequestId,
      anchor = contact.accountAnchorDeviceId,
      trusted = contact.trustedAt,
      revived = contact.revivedAt,
      publicKey = contact.publicKeyBase64,
      signing = contact.signingPublicKeyBase64,
      own = contact.ownDevice;

  final String account, device, publicKey, reason;
  final String? pairing, anchor, signing;
  final DateTime trusted, sentAt;
  final DateTime? revived;
  final bool own;

  bool matches(ContactRecord live) =>
      live.canSendOutbound &&
      account == live.accountId &&
      device == live.deviceId &&
      own == live.ownDevice &&
      pairing == live.pairingRequestId &&
      anchor == live.accountAnchorDeviceId &&
      trusted == live.trustedAt &&
      revived == live.revivedAt &&
      publicKey == live.publicKeyBase64 &&
      signing == live.signingPublicKeyBase64;
}
