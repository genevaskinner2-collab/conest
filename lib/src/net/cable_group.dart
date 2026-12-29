part of '../messenger_controller.dart';

/// A group route can live only as long as the authenticated membership
/// and peer keys that produced the challenge. Never serialize this token.
typedef _GroupCableProof = ({
  String groupId,
  int version,
  String device,
  String account,
  String key,
  String signing,
  String? iroh,
  DeviceListView? view,
  int? epoch,
  Object owner,
});

extension _GroupCable on MessengerController {
  // An unknown beacon should not walk the entire group roster. Index only
  // device IDs already present in the current snapshot, never beacon IDs.
  static final _rosters = Expando<Map<String, GroupRecord>>();
  static final _fileProofs = Expando<({int? port, int? binary, DateTime at})>();

  Map<String, GroupRecord> _cableRoster() {
    final me = identity?.deviceId;
    if (me == null) return const {};
    final groups = _snapshot.groups;
    return _rosters[groups] ??= {
      for (final group in groups.reversed)
        if (group.localRemovedAt == null && group.hasActiveMember(me))
          for (final id in group.activeMemberDeviceIds)
            if (id != me) id: group,
    };
  }

  _GroupCableProof? _groupCableProof(String deviceId) {
    if (!_cableLinksActive) return null;
    final group = _cableRoster()[deviceId];
    if (group == null || _isCableContact(deviceId)) return null;
    return _cableMembership(group, deviceId);
  }

  _GroupCableProof? _cableMembership(GroupRecord group, String deviceId) {
    final me = identity;
    if (!_cableLinksActive ||
        me == null ||
        me.deviceId == deviceId ||
        group.localRemovedAt != null ||
        !group.hasActiveMember(me.deviceId) ||
        !group.hasActiveMember(deviceId) ||
        _isRevokedGroupMember(group, me.deviceId)) {
      return null;
    }
    final profile = group.memberProfileFor(deviceId);
    final signing = profile?.signingPublicKeyBase64;
    if (profile == null ||
        signing == null ||
        signing.isEmpty ||
        profile.publicKeyBase64.isEmpty ||
        profile.accountId.isEmpty) {
      return null;
    }
    final peer = _groupMemberContact(group, deviceId);
    if (peer == null ||
        !peer.canSendOutbound ||
        peer.accountKeysDiffer ||
        peer.unverifiedPublicKeyBase64 != null ||
        peer.accountId != profile.accountId ||
        peer.publicKeyBase64 != profile.publicKeyBase64 ||
        peer.signingPublicKeyBase64 != signing ||
        peer.irohEndpointId != profile.irohEndpointId ||
        !_effectiveTransports(peer).lan) {
      return null;
    }
    final policy = peer.routing.effectivePolicy(
      TransportKind.lan,
      me.connectivity,
    );
    if (policy != TransportPolicy.automatic &&
        policy != TransportPolicy.preferred) {
      return null;
    }
    final view = _deviceListViews[group.groupId];
    return (
      groupId: group.groupId,
      version: group.membershipVersion,
      device: deviceId,
      account: peer.accountId,
      key: peer.publicKeyBase64,
      signing: signing,
      iroh: peer.irohEndpointId,
      view: view,
      epoch: view?.epoch,
      owner: _contactApprovalGeneration,
    );
  }

  bool _cableIdentityMatches(ContactRecord peer) {
    final live =
        _indexedContactByDeviceId(peer.deviceId) ??
        _contactByDeviceId(peer.deviceId);
    if (live != null && live.canSendOutbound) {
      return _isCableContact(peer.deviceId) && peer.sameRecipientAs(live);
    }
    final proof = _groupCableProof(peer.deviceId);
    return proof != null &&
        peer.accountId == proof.account &&
        peer.publicKeyBase64 == proof.key &&
        peer.signingPublicKeyBase64 == proof.signing &&
        peer.irohEndpointId == proof.iroh;
  }

  List<PeerEndpoint> _cableRoutesFor(ContactRecord peer) {
    final links = _cable;
    if (links == null || links.table.isEmpty || !_cableIdentityMatches(peer)) {
      return const [];
    }
    return links.candidateRoutes(peer.deviceId);
  }

  /// Group proofs never install an endpoint in the direct chat cache.
  GroupCableFileEndpoint? _groupCableFileEndpoint(ContactRecord peer) {
    final links = _cable;
    if (links == null ||
        links.table.isEmpty ||
        _isCableContact(peer.deviceId)) {
      return null;
    }
    if (!_cableIdentityMatches(peer)) return null;
    return links.groupFileEndpoint(peer.deviceId);
  }

  /// Wake only unfinished downloads in a group containing this peer.
  /// Periodic confirmation of an unchanged port must not reset transfers.
  void _groupCableChanged(LinkEntry entry, {bool removed = false}) {
    if (_disposed || !_cableLinksActive) return;
    final ports = removed ? null : _cable?.filePortsFor(entry);
    final previous = _fileProofs[entry];
    final at = entry.confirmedAt;
    if (removed || at == null) {
      _fileProofs[entry] = null;
    } else {
      _fileProofs[entry] = (port: ports?.direct, binary: ports?.binary, at: at);
      // Refreshing a continuous proof is silent. Reacquiring an expired
      // proof can wake downloads even when the port did not change.
      if (previous != null &&
          previous.port == ports?.direct &&
          previous.binary == ports?.binary &&
          CablePolicy.proof(
            at.difference(previous.at).inMicroseconds,
            0,
            group: true,
          ).file) {
        return;
      }
    }
    if (removed && _cable?.isGroupEntry(entry) == true) {
      _blockStripers.remove(entry.deviceId)?.resetRoutes(retirePending: true);
    }
    for (final session in _groupFileSessions.values.toList(growable: false)) {
      if (session.preferences.paused ||
          session.download.state == GroupFileDownloadState.complete) {
        continue;
      }
      final group = _groupById(session.event.groupId);
      if (group == null || _cableMembership(group, entry.deviceId) == null) {
        continue;
      }
      if (_groupFileDiscoveryInFlight.contains(session.event.eventId)) {
        if (session.transport.interruptAvailability()) {
          _groupFileRediscover.add(session);
        }
      } else {
        _resumeGroupDiscovery(session);
      }
    }
  }

  /// Use the same encrypted channel as group discovery. An older peer
  /// ignores this unrecognized control. Neither end sends a contact invite,
  /// a list of addresses, or anything to a relay or forwarding peer.
  Future<bool> _sendGroupCableProbe(
    _GroupCableProof proof,
    String id,
    PeerEndpoint route, {
    required bool reply,
  }) async {
    final links = _cable;
    final group = _groupById(proof.groupId);
    if (links == null ||
        group == null ||
        route.kind != PeerRouteKind.lan ||
        route.protocol != PeerRouteProtocol.tcp ||
        route.host.contains(':') ||
        !isValidLanDirectHost(route.host)) {
      return false;
    }
    final peer = _groupMemberContact(group, proof.device);
    if (peer == null) return false;
    void check() {
      final live = _groupById(proof.groupId);
      if (live == null ||
          _cableMembership(live, proof.device) != proof ||
          (reply
              ? !links
                    .replyRoutes(proof.device)
                    .any((r) => r.routeKey == route.routeKey)
              : !links.probeCurrent(id, proof.device, route))) {
        throw const TransportSendCancelled('Group cable probe retired.');
      }
    }

    try {
      check();
      final me = _requireIdentity();
      final ports = reply
          ? LinkPorts.tryParse(_linkPortsPayload()['linkPorts'])
          : null;
      final envelope = await _crypto.encryptPayloadEnvelope(
        kind: 'group_history',
        messageId: _randomId('gcable'),
        conversationId: proof.groupId,
        senderAccountId: me.accountId,
        senderDeviceId: me.deviceId,
        recipientDeviceId: proof.device,
        contact: peer,
        plaintext: jsonEncode({
          'version': 1,
          'groupId': proof.groupId,
          'type': 'cable_probe',
          'probeId': id,
          'reply': reply,
          if (!reply) 'probedAddress': route.host,
          if (ports != null)
            'linkPorts': LinkPorts(
              iroh4: ports.iroh4,
              direct: ports.direct,
              binary: ports.binary,
            ).toJson(),
        }),
        createdAt: _now().toUtc(),
      );
      check();
      await _deliverAcrossRoutes(
        routes: [route],
        recipientDeviceId: proof.device,
        envelope: envelope,
        beforeHandoff: check,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  void _handleGroupCableProbe(
    GroupRecord group,
    ContactRecord sender,
    RelayEnvelope envelope,
    Map<String, dynamic> payload,
  ) {
    final links = _cable;
    final id = payload['probeId'];
    if (links == null ||
        !identical(group, _groupById(group.groupId)) ||
        payload['groupId'] != group.groupId ||
        payload['version'] != 1 ||
        id is! String ||
        id.isEmpty ||
        id.length > 128 ||
        sender.deviceId != envelope.senderDeviceId ||
        sender.accountId != envelope.senderAccountId ||
        identity?.deviceId != envelope.recipientDeviceId ||
        _now().difference(envelope.createdAt).abs() >
            const Duration(minutes: 5)) {
      return;
    }
    final proof = _cableMembership(group, sender.deviceId);
    if (proof == null ||
        sender.accountId != proof.account ||
        sender.publicKeyBase64 != proof.key ||
        sender.signingPublicKeyBase64 != proof.signing) {
      return;
    }
    if (payload['reply'] == true) {
      if (!links.awaitingReply(id, sender.deviceId)) return;
      final ports = LinkPorts.tryParse(payload['linkPorts']);
      links.onProbeReply(
        id,
        sender.deviceId,
        groupProof: proof,
        replyPorts: LinkPorts(
          iroh4: ports?.iroh4,
          direct: ports?.direct,
          binary: ports?.binary,
        ),
      );
      return;
    }
    final address = payload['probedAddress'];
    if (payload['reply'] != false ||
        address is! String ||
        address.contains(':') ||
        !isValidLanDirectHost(address) ||
        !links.ownV4Addresses.contains(address)) {
      return;
    }
    // Reply only on locally observed interfaces. The authenticated request
    // cannot supply a return address or ask us to contact another host.
    final routes = links
        .replyRoutes(sender.deviceId)
        .where((r) => !r.host.contains(':'))
        .take(3)
        .toList(growable: false);
    if (routes.isEmpty) return;
    _afterProcessing('Group cable reply', () async {
      for (final route in routes) {
        if (!links.ownV4Addresses.contains(address)) return;
        if (await _sendGroupCableProbe(proof, id, route, reply: true)) return;
      }
    });
  }
}
