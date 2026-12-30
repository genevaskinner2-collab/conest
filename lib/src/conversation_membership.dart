part of 'messenger_controller.dart';

typedef _MembershipKey = (String, String);
typedef _Ticket = PendingGroupMembershipDelivery;
typedef _MembershipPayload = ({
  String? proofId,
  GroupRecord recorded,
  bool Function(ContactRecord, bool)? mayDeliver,
  String Function(bool departure) encode,
  bool Function() valid,
});

// A second poll can run while a transport waits. A fresh replacement or
// another vault has a different row and never inherits an old send's lock.
final _membershipSending = Expando<bool>();

extension _ConversationMembership on MessengerController {
  bool _membershipSession(Object owner) =>
      !_historyInactive && conestActive && identical(owner, _directInboxOwner);

  bool _membershipDeparture(GroupRecord group, String device) =>
      group.removedDeviceIds.contains(device) ||
      (group.isDissolved && group.memberDeviceIds.contains(device));

  bool _memberMayPublish(GroupRecord group, String device) =>
      group.localRemovedAt == null &&
      (group.isDissolved
          ? group.ownerDeviceId == device
          : group.hasActiveMember(device));

  /// First sends and retries use the same signed proof and invitation
  /// binding. Former members receive only the snapshot at their departure.
  Future<_MembershipPayload?> _membershipPayload(
    GroupRecord group,
    String reason,
    Object owner,
    String? detached,
  ) async {
    final history = _groupHistory;
    final id = group.groupId;
    bool live() =>
        _membershipSession(owner) &&
        identical(history, _groupHistoryService) &&
        identical(group, _groupById(id));
    void check() {
      if (!live()) {
        throw const TransportSendCancelled('Group publication changed.');
      }
    }

    final current = detached == null
        ? _refreshGroupMemberProfiles(group)
        : group;
    GroupMembershipRecord? record;
    bool Function(ContactRecord, bool)? mayDeliver;
    String? root;
    bool Function() valid = live;
    try {
      if (detached != null) {
        final publication = await history.membershipPublication(
          id,
          proofId: detached,
        );
        if (!live() || publication == null || publication.head.id != detached) {
          return null;
        }
        record = publication.head;
        mayDeliver = publication.mayDeliver;
        valid = () => live() && publication.current();
      } else {
        final proof = await history.prepareMembership(
          current,
          validatePublication: check,
        );
        if (!live()) return null;
        if (proof != null) {
          final publication = await history.membershipPublication(id);
          if (!live() ||
              publication == null ||
              publication.head.id != proof.eventId) {
            return null;
          }
          record = publication.head;
          mayDeliver = publication.mayDeliver;
          valid = () => live() && publication.current();
          if (current.memberAccounts.isNotEmpty) {
            root = await history.invitationRoot(current, proof.encode());
          }
        }
      }
    } catch (error) {
      if (!live()) return null;
      appendDebugLog('Group membership history pending: $error');
      // Unsigned legacy groups can predate an owner signing key. Never
      // downgrade an account group or a pinned departure after an error.
      if (detached != null ||
          group.memberAccounts.isNotEmpty ||
          group.memberProfileFor(group.ownerDeviceId)?.signingPublicKeyBase64 !=
              null) {
        return null;
      }
    }
    if (!valid() || (record == null && current.memberAccounts.isNotEmpty)) {
      return null;
    }
    final proof = record?.proof.encode();
    final recorded = record?.group ?? group.signedView;
    if (recorded.groupId != id || recorded.createdAt != group.createdAt) {
      return null;
    }
    if (detached == null &&
        (recorded.membershipVersion != current.membershipVersion ||
            !GroupMembershipHistory.sameMembership(
              recorded,
              current.signedView,
            ))) {
      return null;
    }
    String encode(GroupRecord snapshot, String? invitationRoot) => jsonEncode({
      'version': 1,
      'reason': reason,
      'group': _groupForWire(snapshot),
      'historyProof': ?proof,
      'historyRoot': ?invitationRoot,
      if (snapshot.memberAccounts.isNotEmpty)
        'lists': _listsPayloadFor(snapshot),
    });
    late final departure = encode(recorded, null);
    late final present = encode(
      _signedDeliveryView(current, record == null ? null : recorded),
      root,
    );
    return (
      proofId: record?.id,
      recorded: recorded,
      mayDeliver: mayDeliver,
      encode: (former) => former || detached != null ? departure : present,
      valid: valid,
    );
  }

  Future<void> _sendGroupMembershipUpdate(
    GroupRecord group, {
    required List<String> targetDeviceIds,
    required String reason,
  }) async {
    final owner = _directInboxOwner;
    final me = identity;
    final live = _groupById(group.groupId);
    if (me == null ||
        live == null ||
        !_membershipSession(owner) ||
        !_memberMayPublish(live, me.deviceId) ||
        group.membershipVersion != live.membershipVersion ||
        group.createdAt != live.createdAt ||
        (!identical(group, live) &&
            !GroupMembershipHistory.sameMembership(
              group.signedView,
              live.signedView,
            ))) {
      return;
    }
    final profiled = GroupMembershipHistory.retainFormerProfiles(
      _refreshGroupMemberProfiles(live),
      [live],
    );
    if (!_sameGroupMemberProfiles(profiled, live)) _upsertGroup(profiled);
    final current = _groupById(group.groupId);
    if (current == null) return;
    await _dispatchMembership(current, reason, owner, {
      for (final device in targetDeviceIds)
        if (device != me.deviceId) device: null,
    });
  }

  Map<String, ContactRecord> _membershipTargets(
    GroupRecord group,
    String self,
    Iterable<String> requested,
  ) {
    final targets = <String, ContactRecord>{};
    for (final device in requested) {
      if (device == self ||
          (!group.hasActiveMember(device) &&
              !_membershipDeparture(group, device))) {
        continue;
      }
      final peer = _groupMemberContact(group, device, forReservation: true);
      if (peer != null && !peer.isArchived) targets[device] = peer;
    }
    return targets;
  }

  /// An incoming leave has no independent sender ack. Save this owner's
  /// signed projection and every delivery obligation in one vault write,
  /// before any asynchronous proof preparation or carrier work. On failure
  /// the journal already holds the change. A flush must retry these rows.
  Future<void> _reserveSignedMembership(
    GroupRecord group, {
    required String proofId,
    required Iterable<String> targetDeviceIds,
    required String reason,
    required String status,
  }) async {
    final me = identity;
    final owner = _directInboxOwner;
    final generation = _contactApprovalGeneration;
    final id = group.groupId;
    if (me == null ||
        _historyInactive ||
        _contactApprovalOwner == null ||
        !identical(group, _groupById(id)) ||
        group.ownerDeviceId != me.deviceId ||
        !_memberMayPublish(group, me.deviceId)) {
      throw StateError('The group changed before publication.');
    }
    final targets = _membershipTargets(group, me.deviceId, targetDeviceIds);
    final now = _now();
    final queue = <_MembershipKey, _Ticket>{
      for (final row in _snapshot.pendingGroupMembershipDeliveries)
        (row.groupId, row.targetDeviceId): row,
    };
    final reserved = <String, _Ticket>{};
    for (final device in targets.keys) {
      final key = (id, device);
      if (!changeMembershipTicket(
        previous: queue[key]?.membershipVersion,
        incoming: group.membershipVersion,
      )) {
        continue;
      }
      final row = _Ticket(
        groupId: id,
        targetDeviceId: device,
        membershipVersion: group.membershipVersion,
        signedMembershipId: _membershipDeparture(group, device)
            ? proofId
            : null,
        originalMessageId: _randomId('grpctl'),
        reason: reason,
        lastAttemptedAt: now,
        attempts: 0,
      );
      reserved[device] = row;
      queue[key] = row;
      _membershipSending[row] = true;
    }
    _snapshot = _snapshot.copyWith(
      pendingGroupMembershipDeliveries: queue.values.toList(growable: false),
    );
    try {
      await _persist(status, retryOnFlush: true);
    } finally {
      for (final row in reserved.values) {
        _membershipSending[row] = null;
      }
    }
    if (!_membershipSession(owner) ||
        !identical(generation, _contactApprovalGeneration) ||
        reserved.isEmpty) {
      return;
    }
    // A busy reply window, retired session or concurrent ack is harmless.
    // The usual retry path may only claim these exact, still-current rows.
    _afterProcessing(
      'Group membership update',
      () => _dispatchMembership(group, reason, owner, reserved),
    );
  }

  Future<void> _retryPendingMembershipDeliveries({
    bool force = false,
    String? onlyDevice,
  }) async {
    final owner = _directInboxOwner;
    final me = identity;
    final pending = _snapshot.pendingGroupMembershipDeliveries;
    if (pending.isEmpty || me == null || !_membershipSession(owner)) return;
    final now = _now();
    final batches = <(GroupRecord, String, String?), Map<String, _Ticket?>>{};
    final retired = Set<_Ticket>.identity();
    final leaves = <_Ticket>[];
    final groups = {for (final group in _snapshot.groups) group.groupId: group};
    for (final entry in pending) {
      final device = entry.targetDeviceId;
      if ((onlyDevice != null && device != onlyDevice) ||
          _membershipSending[entry] == true) {
        continue;
      }
      final group = groups[entry.groupId];
      final active = group != null && group.hasActiveMember(device);
      if (entry.departure != null || entry.reason == 'group_leave') {
        if (group == null || !active || !_validDeparture(group, me, entry)) {
          retired.add(entry);
        } else if (planMembershipRetry(
              queued: entry.membershipVersion,
              live: group.membershipVersion,
              attempts: entry.attempts,
              elapsed: now.difference(entry.lastAttemptedAt),
              active: true,
              departing: false,
              pinned: false,
              blocked: false,
              force: force,
            ) ==
            MembershipAction.current) {
          leaves.add(entry);
        }
        continue;
      }
      final departing = group != null && _membershipDeparture(group, device);
      final action = planMembershipRetry(
        queued: entry.membershipVersion,
        live: group?.membershipVersion,
        attempts: entry.attempts,
        elapsed: now.difference(entry.lastAttemptedAt),
        active: active,
        departing: departing,
        pinned: entry.signedMembershipId != null,
        blocked:
            group == null ||
            !_memberMayPublish(group, me.deviceId) ||
            device == me.deviceId ||
            _isRevokedGroupMember(group, device),
        force: force,
      );
      if (action == MembershipAction.retire) {
        retired.add(entry);
      } else if (group != null && action != MembershipAction.hold) {
        final proof = action == MembershipAction.signedDeparture
            ? entry.signedMembershipId
            : null;
        (batches[(group, entry.reason, proof)] ??= {})[device] = entry;
      }
    }
    if (!_membershipSession(owner)) return;
    try {
      if (retired.isNotEmpty) {
        _snapshot = _snapshot.copyWith(
          pendingGroupMembershipDeliveries: [
            for (final row in _snapshot.pendingGroupMembershipDeliveries)
              if (!retired.contains(row)) row,
          ],
        );
        await _saveSnapshotSilently(notify: false);
      }
      if (leaves.isNotEmpty && _membershipSession(owner)) {
        await _retryDepartures(owner, me, leaves);
      }
      for (final batch in batches.entries) {
        if (!_membershipSession(owner)) return;
        final (group, reason, detached) = batch.key;
        await _dispatchMembership(
          group,
          reason,
          owner,
          batch.value,
          detached: detached,
        );
      }
    } catch (error) {
      if (_membershipSession(owner)) {
        appendDebugLog('Membership retry pending: $error');
      }
    }
  }

  /// Reserve all recipients for one signed snapshot and commit the queue
  /// before any handoff. An ack arriving during preparation must never be
  /// undone by this persistence step.
  Future<void> _dispatchMembership(
    GroupRecord group,
    String reason,
    Object owner,
    Map<String, _Ticket?> requested, {
    String? detached,
  }) async {
    final me = identity;
    final id = group.groupId;
    if (requested.isEmpty ||
        me == null ||
        !_membershipSession(owner) ||
        !identical(group, _groupById(id)) ||
        !_memberMayPublish(group, me.deviceId)) {
      return;
    }
    final targets = _membershipTargets(group, me.deviceId, requested.keys);
    if (targets.isEmpty) return;
    final payload = await _membershipPayload(group, reason, owner, detached);
    if (!_membershipSession(owner) || !identical(group, _groupById(id))) return;
    final now = _now();
    final queue = <_MembershipKey, _Ticket>{
      for (final row in _snapshot.pendingGroupMembershipDeliveries)
        (row.groupId, row.targetDeviceId): row,
    };
    final sending = <_Ticket, (ContactRecord, String)>{};
    var changed = false;
    for (final MapEntry(key: device, value: peer) in targets.entries) {
      final prior = requested[device];
      final key = (id, device);
      final pending = queue[key];
      if (prior != null &&
          (!identical(pending, prior) || _membershipSending[prior] == true)) {
        continue;
      }
      final departing = _membershipDeparture(group, device);
      final version = detached == null
          ? group.membershipVersion
          : prior!.membershipVersion;
      if (!changeMembershipTicket(
        previous: pending?.membershipVersion,
        incoming: version,
      )) {
        continue;
      }
      final live = _groupMemberContact(group, device, forReservation: true);
      if (live == null ||
          !peer.sameRecipientAs(live) ||
          live.irohEndpointId != peer.irohEndpointId ||
          live.isArchived) {
        continue;
      }
      final ready =
          payload != null &&
          payload.valid() &&
          !live.pendingVerification &&
          payload.recorded.membershipVersion == version &&
          (!departing || _membershipDeparture(payload.recorded, device)) &&
          (payload.mayDeliver?.call(live, departing) ?? true);
      if (!ready && prior != null) continue;
      // Unsigned legacy rosters only have the local profile. A signed
      // removal can contain a newer display profile for a former contact.
      // Its authority is the grant immediately before the removal.
      final signed = payload?.recorded.memberProfileFor(device);
      if (ready &&
          payload.mayDeliver == null &&
          signed != null &&
          (signed.accountId != live.accountId ||
              signed.publicKeyBase64 != live.publicKeyBase64 ||
              (signed.signingPublicKeyBase64 != null &&
                  signed.signingPublicKeyBase64 !=
                      live.signingPublicKeyBase64))) {
        continue;
      }
      final row = _Ticket(
        groupId: id,
        targetDeviceId: device,
        membershipVersion: version,
        signedMembershipId: departing ? payload?.proofId : null,
        originalMessageId: _randomId('grpctl'),
        reason: reason,
        lastAttemptedAt: now,
        attempts: ready ? (prior?.attempts ?? 0) + 1 : 0,
      );
      queue[key] = row;
      changed = true;
      if (ready) {
        sending[row] = (live, payload.encode(departing));
      }
    }
    if (!changed ||
        !_membershipSession(owner) ||
        !identical(group, _groupById(id))) {
      return;
    }
    final reserved = queue.values.toList(growable: false);
    _snapshot = _snapshot.copyWith(pendingGroupMembershipDeliveries: reserved);
    for (final row in sending.keys) {
      _membershipSending[row] = true;
    }
    try {
      await _saveSnapshotSilently(notify: false);
      if (payload == null) return;
      for (final entry in sending.entries) {
        if (!payload.valid()) return;
        final row = entry.key;
        final (peer, text) = entry.value;
        final target = row.targetDeviceId;
        void check() {
          final current = _snapshot.pendingGroupMembershipDeliveries;
          final contact = _groupMemberContact(group, target);
          if (!payload.valid() ||
              !_memberMayPublish(group, me.deviceId) ||
              (!identical(current, reserved) && !current.contains(row)) ||
              contact == null ||
              !peer.sameRecipientAs(contact) ||
              contact.irohEndpointId != peer.irohEndpointId ||
              contact.pendingVerification ||
              contact.isArchived ||
              (!group.hasActiveMember(target) &&
                  !_membershipDeparture(group, target))) {
            throw const TransportSendCancelled('Group delivery changed.');
          }
        }

        try {
          check();
          final envelope = await _crypto.encryptPayloadEnvelope(
            kind: 'group_membership',
            messageId: row.originalMessageId,
            conversationId: id,
            senderAccountId: me.accountId,
            senderDeviceId: me.deviceId,
            recipientDeviceId: target,
            contact: peer,
            plaintext: text,
            createdAt: now.toUtc(),
          );
          check();
          await _deliverToContact(
            contact: peer,
            recipientDeviceId: target,
            envelope: envelope,
            beforeHandoff: check,
          );
        } catch (_) {
          // The durable entry remains unless it was replaced or acknowledged.
        }
      }
    } finally {
      for (final row in sending.keys) {
        _membershipSending[row] = null;
      }
    }
  }

  Future<void> _sendGroupMembershipAck(
    RelayEnvelope original, {
    required GroupRecord group,
    required ContactRecord sender,
  }) async {
    final owner = _directInboxOwner;
    final me = identity;
    if (me == null ||
        sender.accountId != original.senderAccountId ||
        sender.deviceId != original.senderDeviceId ||
        group.groupId != original.conversationId) {
      return;
    }
    void check() {
      final current = _groupById(group.groupId);
      final peer = current == null
          ? null
          : _groupMemberContact(current, sender.deviceId);
      if (!_membershipSession(owner) ||
          !_directInboxCurrent(owner, original) ||
          current == null ||
          current.membershipVersion != group.membershipVersion ||
          current.createdAt != group.createdAt ||
          peer == null ||
          !sender.sameRecipientAs(peer) ||
          peer.pendingVerification ||
          peer.isArchived) {
        throw const TransportSendCancelled('Group acknowledgment changed.');
      }
    }

    try {
      check();
      final payload = jsonEncode({
        'version': 1,
        'groupId': group.groupId,
        'membershipVersion': group.membershipVersion,
        'acknowledgedMessageId': original.messageId,
      });
      final envelope = await _crypto.encryptPayloadEnvelope(
        kind: 'group_membership_ack',
        messageId: _randomId('grpctlack'),
        conversationId: group.groupId,
        senderAccountId: me.accountId,
        senderDeviceId: me.deviceId,
        recipientDeviceId: original.senderDeviceId,
        contact: sender,
        plaintext: payload,
        createdAt: _now().toUtc(),
        acknowledgedMessageId: original.messageId,
      );
      check();
      await _deliverToContact(
        contact: sender,
        recipientDeviceId: sender.deviceId,
        envelope: envelope,
        beforeHandoff: check,
      );
    } catch (_) {
      // The next authenticated membership copy can still be acknowledged.
    }
  }

  Future<void> _handleGroupMembershipAck(RelayEnvelope envelope) async {
    final owner = _directInboxOwner;
    final groupId = envelope.conversationId;
    final group = _groupById(groupId);
    final device = envelope.senderDeviceId;
    final id = envelope.acknowledgedMessageId;
    if (group == null ||
        id == null ||
        id.isEmpty ||
        !_membershipSession(owner) ||
        !_directInboxCurrent(owner, envelope)) {
      return;
    }
    final sender = _groupMemberContact(group, device);
    if (sender == null ||
        sender.pendingVerification ||
        sender.isArchived ||
        sender.accountId != envelope.senderAccountId) {
      return;
    }
    final decoded = await _crypto.decryptMessage(
      contact: sender,
      envelope: envelope,
    );
    if (!_membershipSession(owner) || !_directInboxCurrent(owner, envelope)) {
      return;
    }
    final live = _groupById(groupId);
    if (live == null || live.createdAt != group.createdAt) return;
    final peer = _groupMemberContact(live, device);
    if (peer == null ||
        !sender.sameRecipientAs(peer) ||
        peer.pendingVerification ||
        peer.isArchived) {
      return;
    }
    final payload = jsonDecode(decoded);
    if (payload is! Map<String, dynamic> ||
        payload['groupId'] != groupId ||
        (payload.containsKey('version') && payload['version'] != 1) ||
        payload['acknowledgedMessageId'] != id) {
      return;
    }
    final version = payload['membershipVersion'] ?? live.membershipVersion;
    if (version is! int) return;
    final pending = _snapshot.pendingGroupMembershipDeliveries;
    final remaining = pending
        .where(
          (row) =>
              row.groupId != groupId ||
              row.targetDeviceId != device ||
              row.departure != null ||
              !changeMembershipTicket(
                previous: row.membershipVersion,
                incoming: version,
                ack: true,
                exact: row.originalMessageId == id,
              ),
        )
        .toList(growable: false);
    if (remaining.length == pending.length) return;
    _snapshot = _snapshot.copyWith(pendingGroupMembershipDeliveries: remaining);
    _reachability.noteAnySignal(device, at: envelope.createdAt);
    await _persist('Group ${live.title} membership ack from ${peer.alias}.');
  }
}
