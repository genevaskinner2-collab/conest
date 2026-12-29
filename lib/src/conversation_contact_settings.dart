part of 'messenger_controller.dart';

extension _ConversationContactSettings on MessengerController {
  Future<void> _editContactProfile(String id, String alias, String bio) async {
    final peer = _contactByDeviceId(id);
    if (peer == null) throw ArgumentError('Contact no longer exists.');
    final label = alias.trim();
    _replaceContactRecord(
      peer.copyWith(
        alias: label.isEmpty ? peer.displayName : label,
        bio: bio.trim(),
      ),
    );
    await _persist('Contact profile updated.');
  }

  /// Pack only active local carriers. The shared effective-policy resolver
  /// remains authoritative for device and contact overrides.
  int _carrierPolicies(
    ContactRoutingPreferences preferences,
    GlobalConnectivityPreferences? global,
  ) {
    if (global == null) return 0;
    var plan = 0;
    void include(TransportKind kind) {
      plan |=
          preferences.effectivePolicy(kind, global).index << (2 * kind.index);
    }

    if (_snapshot.matrixSession != null) include(TransportKind.matrix);
    for (final kind in _carrierTransports.keys) {
      include(kind);
    }
    return plan;
  }

  Future<void> _editContactRouting(
    String id,
    ContactRoutingPreferences prefs,
  ) async {
    final owner = appModeOwner;
    final me = identity;
    final index = _snapshot.contacts.indexWhere((row) => row.deviceId == id);
    if (index < 0 || me == null) return;
    final original = _snapshot.contacts[index];
    final before = original.routing;
    // Private holder settings come only from the owner's separate review.
    // No mutable input collection may change policy during persistence.
    final selected = prefs.copyWith(
      privateHolder: before.privateHolder,
      transportPolicies: Map.unmodifiable(prefs.transportPolicies),
      contentRefusals: ContentRefusals(
        Map.unmodifiable({
          for (final entry in prefs.contentRefusals.byTransport.entries)
            entry.key: Set<ContentClass>.unmodifiable(entry.value),
        }),
      ),
    );
    final oldPlan = _carrierPolicies(before, me.connectivity);
    RoutingChange decide(ContactRecord row) => RoutingChange.decide(
      current: _composeOwner(owner, me),
      sendable: row.canSendOutbound,
      global: identity != null,
      carried: before.carryForContact,
      carry: row.routing.carryForContact,
      refusals: before.contentRefusals != row.routing.contentRefusals,
      before: oldPlan,
      after: _carrierPolicies(row.routing, identity?.connectivity),
    );
    final edited = original.copyWith(routing: selected);
    final change = decide(edited);
    if (!change.apply) return;
    if (change.withdraw) _withdrawForwards((device) => device == id);
    final rows = List<ContactRecord>.of(_snapshot.contacts);
    rows[index] = edited;
    _snapshot = _snapshot.copyWith(contacts: rows);
    _reviewRetainedPermissions(peerId: id);
    _reviewCablePermissions(peerId: id);
    await _persist('Routing preferences updated for ${edited.alias}.');
    if (!_composeOwner(owner, me)) return;
    final peer = _composePeer(edited);
    if (peer == null || peer.pairingRequestId != edited.pairingRequestId) {
      return;
    }
    _resumeInboundWithoutFileRoute(id);
    // If another edit landed during the save, advertise only the live
    // policy. Keep the original baseline so a later cosmetic edit cannot
    // swallow a carrier withdrawal.
    final live = identical(peer, edited) && identical(identity, me)
        ? change
        : decide(peer);
    if (live.advertise) {
      unawaited(
        _sendReciprocalContactExchange(
          peer,
          recipientKnowsIdentity: true,
        ).catchError((Object _) => false),
      );
    }
    if (live.announceRefusals) {
      unawaited(
        _sendRouteUpdate(
          peer,
          requestReply: false,
          reason: 'content_refusals',
        ).catchError((Object _) => false),
      );
    }
  }

  ContentRefusals _ownContentRefusalsFor(ContactRecord contact) =>
      (_snapshot.identity?.connectivity.contentRefusals ?? ContentRefusals.none)
          .union(contact.routing.contentRefusals);

  void _retireContactSignals(String id) {
    _reachability.retireRefusalObservation(id);
    _heartbeatFlights.remove(id);
    _pendingRouteUpdateProbes.retire({id});
    _peerAvailability.retire(id);
    _carrierRefreshAskedAt.remove(id);
    _carrierRefreshAskedDigest.remove(id);
  }

  /// Legacy snapshots retain only the last change. New observations are
  /// local to this trust relationship and survive identical announcements.
  String _refusalOwner(IdentityRecord me, ContactRecord peer) => _historyStamp([
    'contact-refusals-v1',
    me.deviceId,
    me.accountId,
    me.publicKeyBase64,
    me.signingPublicKeyBase64,
    peer.deviceId,
    peer.accountId,
    peer.publicKeyBase64,
    peer.signingPublicKeyBase64,
    peer.trustedAt.microsecondsSinceEpoch,
    peer.revivedAt?.microsecondsSinceEpoch,
  ]);

  void _applyPeerContentRefusals(
    ContactRecord sender,
    Object? json, {
    required DateTime sentAt,
  }) {
    final me = identity;
    final peer = _composePeer(sender);
    if (me == null ||
        peer == null ||
        !peer.canSendOutbound ||
        peer.pairingRequestId != sender.pairingRequestId) {
      return;
    }
    // Legacy builds omitted this field. Malformed declarations cannot
    // replace a previously valid refusal with an empty permission list.
    if (json != null) {
      if (json is! Map || json.length > 64) return;
      for (final entry in json.entries) {
        final names = entry.value;
        if (entry.key is! String ||
            names is! List ||
            names.length > 64 ||
            names.any((name) => name is! String)) {
          return;
        }
      }
    }
    final id = peer.deviceId;
    final binding = _refusalOwner(me, peer);
    final observation = _reachability.recordByDeviceId(id)?.refusalObservation;
    final previous = observation == null
        ? (peer.revivedAt == null ? peer.peerContentRefusalsAt : null)
        : (observation.owner == binding ? observation.at : null);
    final at = refusalTime(
      current: !_historyInactive,
      sent: sentAt,
      previous: previous,
      now: _now(),
    );
    if (at == null) return;
    final refusals = ContentRefusals.fromJson(json);
    _reachability.noteRefusalObservation(id, binding, at);
    if (refusals != peer.peerContentRefusals) {
      _replaceContactRecord(
        peer.copyWith(peerContentRefusals: refusals, peerContentRefusalsAt: at),
      );
      _reviewRetainedPermissions(peerId: id);
    }
    unawaited(_saveSnapshotSilently(notify: false, debounce: true));
  }
}
