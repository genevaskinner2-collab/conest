part of 'messenger_controller.dart';

extension _ConversationPresence on MessengerController {
  LinkStatus _reachabilityLinkStatus(String deviceId) {
    final record = _reachability.recordByDeviceId(deviceId);
    return _reachabilityStatusForRecord(record);
  }

  LinkStatus _reachabilityStatusForRecord(ContactReachabilityRecord? record) {
    if (record == null) return LinkStatus.unknown;
    final at = _now().microsecondsSinceEpoch;
    int? age(DateTime? stamp) =>
        stamp == null ? null : at - stamp.microsecondsSinceEpoch;
    return switch (observedLink(
      success: age(record.lastTwoWaySuccessAt),
      signal: age(record.lastAnySignalAt),
      failure: age(record.lastFailureAt),
    )) {
      LinkObservation.twoWay => LinkStatus.twoWay,
      LinkObservation.inboundOnly => LinkStatus.inboundOnly,
      LinkObservation.failing => LinkStatus.failing,
      LinkObservation.unknown => LinkStatus.unknown,
    };
  }

  /// Devices [contact] knows too: members of groups this device and it
  /// are both still in.
  Set<String> _devicesKnownTo(ContactRecord contact) {
    final me = identity;
    if (me == null) return const {};
    return {
      for (final group in _activeGroups)
        if (group.hasActiveMember(contact.deviceId))
          ...group.activeMemberDeviceIds,
    }..removeAll({contact.deviceId, me.deviceId});
  }

  /// Groups this device is still in.
  Iterable<GroupRecord> get _activeGroups {
    final me = identity;
    return me == null
        ? const []
        : _snapshot.groups.where(
            (group) =>
                group.localRemovedAt == null &&
                group.hasActiveMember(me.deviceId),
          );
  }

  bool _mayShareLinks(ContactRecord contact, Map<String, String>? links) {
    if (links == null) return true;
    final peer = _composePeer(contact);
    if (peer == null || !peer.canSendOutbound) return false;
    final remaining = links.keys.toSet();
    for (final group in _activeGroups) {
      if (!group.hasActiveMember(peer.deviceId)) continue;
      for (final id in group.activeMemberDeviceIds) {
        if (remaining.remove(id) && remaining.isEmpty) return true;
      }
    }
    return remaining.isEmpty;
  }

  Map<String, String>? _linksToShareWith(ContactRecord contact) {
    if (!contact.canSendOutbound) return null;
    final links = <String, String>{};
    for (final deviceId in _devicesKnownTo(contact)) {
      final status = linkStatusFor(deviceId);
      if (status == LinkStatus.unknown) continue;
      links[deviceId] = status.name;
      if (links.length == ReportedLinkBook.maxLinks) break;
    }
    return links.isEmpty ? null : links;
  }

  Set<String> _reportScope(String reporter) {
    final contact = _contactByDeviceId(reporter);
    if (contact == null || !contact.canSendOutbound) return const {};
    return {..._devicesKnownTo(contact), ?identity?.deviceId};
  }

  void _applyReportedLinks(
    ContactRecord sender,
    Object? links, {
    required DateTime sentAt,
  }) {
    if (links is! Map || links.length > ReportedLinkBook.maxLinks) return;
    if (_reportedLinks.apply(
      sender.deviceId,
      links,
      known: _reportScope(sender.deviceId),
      sentAt: sentAt,
      now: _now(),
    )) {
      _networkHistoryChanged = true;
    }
  }

  /// This device's own side of the field: the routes that stay awake.
  List<String> _coldAwakeNames() => [
    for (final id in _cold.handleIds)
      if ((_snapshot.identity?.connectivity.coldTransportModes[id] ??
              ColdTransportMode.cold) ==
          ColdTransportMode.alwaysOn)
        id,
    for (final kind in MessengerController._coldExemptKinds) kind.name,
  ];

  /// Transports that reach a contact only while both are awake.
  static const Set<TransportKind> _coldDirectKinds = {
    TransportKind.iroh,
    TransportKind.lan,
    TransportKind.localSend,
    TransportKind.bitchat,
    TransportKind.tor,
    TransportKind.optical,
  };

  /// The direct kinds to leave out for the cold contact [deviceId]: not the
  /// ones it said stay awake.
  Set<TransportKind> _coldDirectKindsFor(String deviceId) {
    final awake = _peerAvailability.awakeNames(deviceId);
    return {
      for (final kind in _coldDirectKinds)
        if (!awake.contains(kind.name)) kind,
    };
  }

  bool _peerIsCold(String id) => _peerAvailability.cold(id, _now());
  bool _skipDirectToColdPeer(String id) =>
      _peerAvailability.skipDirect(id, _now());
  void _noteColdPeerAsleep(String id) => _peerAvailability.asleep(id, _now());
}
