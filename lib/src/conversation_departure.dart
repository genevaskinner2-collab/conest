part of 'messenger_controller.dart';

extension _ConversationDeparture on MessengerController {
  String _departureBinding(
    GroupRecord group,
    IdentityRecord me,
    String recipient,
    String? admission,
  ) {
    final target = group.memberProfileFor(recipient);
    final account = group.accountOf(recipient);
    return _historyStamp([
      'group-leave-v1',
      group.groupId,
      group.createdAt.microsecondsSinceEpoch,
      group.membershipVersion,
      group.ownerDeviceId,
      me.deviceId,
      me.accountId,
      me.publicKeyBase64,
      me.signingPublicKeyBase64,
      me.accountKeyPublicBase64,
      admission,
      recipient,
      target?.accountId,
      target?.publicKeyBase64,
      target?.signingPublicKeyBase64,
      account?.accountKeyBase64,
      account?.admission,
    ]);
  }

  bool _validDeparture(GroupRecord group, IdentityRecord me, _Ticket row) {
    final pinned = row.departure;
    final recipient = row.targetDeviceId;
    return groupDeparture(
          current:
              row.reason == 'group_leave' &&
              row.originalMessageId.isNotEmpty &&
              row.groupId == group.groupId &&
              group.hasActiveMember(recipient) &&
              recipient != me.deviceId &&
              !_isRevokedGroupMember(group, recipient) &&
              !_isRevokedGroupMember(group, me.deviceId),
          fromOwner: group.ownerDeviceId == me.deviceId,
          account: group.memberAccounts.isNotEmpty,
          bound: pinned != null,
          matches:
              pinned != null &&
              pinned.binding ==
                  _departureBinding(group, me, recipient, pinned.admission),
          retry: true,
          departed:
              group.removedDeviceIds.contains(me.deviceId) &&
              !group.hasActiveMember(me.deviceId),
          owner: false,
          version: group.membershipVersion,
          claimed: row.membershipVersion,
        ) ==
        GroupDeparture.retry;
  }

  Future<String?> _departureAdmission(GroupRecord group, String device) async {
    final history = _groupHistory;
    final grant = await history.departureAuthority(
      group.groupId,
      device,
      group.accountOf(device)?.accountId,
    );
    return identical(history, _groupHistoryService) ? grant?.grant : null;
  }

  Future<void> _leaveGroup(String groupId) async {
    final me = _requireIdentity();
    final owner = appModeOwner;
    final session = _directInboxOwner;
    final group = _requireGroup(groupId);
    final self = me.deviceId;
    if (group.ownerDeviceId == self ||
        group.accountOf(self)?.role == GroupAccountRole.owner) {
      throw ArgumentError('The group owner cannot leave.');
    }
    if (!group.hasActiveMember(self)) return;
    if (group.membershipVersion < 1 ||
        group.membershipVersion >= 0x7ffffffffffffffe) {
      throw StateError('The group membership version is invalid.');
    }
    String? grant;
    try {
      grant = await _departureAdmission(group, self);
    } on StateError {
      // A legacy or offline group can have no reconstructed journal.
      // Its departure remains restricted to this exact membership version.
    }
    if (!_composeOwner(owner, me) || !identical(session, _directInboxOwner)) {
      return;
    }
    final live = _groupById(groupId);
    if (live == null || !live.hasActiveMember(self)) return;
    if (live.createdAt != group.createdAt ||
        live.membershipVersion != group.membershipVersion ||
        live.ownerDeviceId != group.ownerDeviceId ||
        live.accountOf(self)?.admission != group.accountOf(self)?.admission ||
        _isRevokedGroupMember(live, self)) {
      throw StateError('The group changed meanwhile. Try again.');
    }

    final now = _now();
    final updated = _removeDepartingDevice(live, self, now);
    _upsertGroup(updated);
    final stored = _requireGroup(groupId);
    final rows = <_Ticket>[];
    // Only the owner can commit a leave for a group with signed accounts.
    final devices = live.memberAccounts.isEmpty
        ? live.memberDeviceIds
        : [live.ownerDeviceId];
    for (final device in devices) {
      if (device == self ||
          !stored.hasActiveMember(device) ||
          stored.memberProfileFor(device) == null ||
          _isRevokedGroupMember(stored, device)) {
        continue;
      }
      final row = _Ticket(
        groupId: groupId,
        targetDeviceId: device,
        membershipVersion: stored.membershipVersion,
        departure: (
          binding: _departureBinding(stored, me, device, grant),
          admission: grant,
        ),
        originalMessageId: _randomId('grpleave'),
        reason: 'group_leave',
        lastAttemptedAt: now,
        attempts: 1,
      );
      rows.add(row);
      _membershipSending[row] = true;
    }
    // A leaver no longer publishes a roster. Replace old pending updates
    // and persist the local leave and its delivery obligations together.
    _snapshot = _snapshot.copyWith(
      pendingGroupMembershipDeliveries: [
        for (final row in _snapshot.pendingGroupMembershipDeliveries)
          if (row.groupId != groupId) row,
        ...rows,
      ],
    );
    await _dispatchDepartures(
      session,
      me,
      rows,
      status: 'Left group ${group.title}.',
    );
  }

  GroupRecord _removeDepartingDevice(
    GroupRecord group,
    String device,
    DateTime at,
  ) => group.copyWith(
    adminDeviceIds: group.adminDeviceIds.where((id) => id != device).toList(),
    moderatorDeviceIds: group.moderatorDeviceIds
        .where((id) => id != device)
        .toList(),
    memberDeviceIds: group.memberDeviceIds.where((id) => id != device).toList(),
    removedDeviceIds: [...group.removedDeviceIds, device],
    membershipVersion: group.membershipVersion + 1,
    updatedAt: at,
  );

  Future<void> _retryDepartures(
    Object owner,
    IdentityRecord me,
    List<_Ticket> due,
  ) async {
    final wanted = Set<_Ticket>.identity()..addAll(due);
    final rows = <_Ticket>[];
    final now = _now();
    final pending = _snapshot.pendingGroupMembershipDeliveries;
    final next = [
      for (final row in pending)
        if (!wanted.contains(row) || _membershipSending[row] == true)
          row
        else
          row.copyWith(attempts: row.attempts + 1, lastAttemptedAt: now),
    ];
    for (var i = 0; i < next.length; i++) {
      if (!identical(next[i], pending[i])) {
        rows.add(next[i]);
        _membershipSending[next[i]] = true;
      }
    }
    if (rows.isEmpty) return;
    _snapshot = _snapshot.copyWith(pendingGroupMembershipDeliveries: next);
    await _dispatchDepartures(owner, me, rows);
  }

  Future<void> _dispatchDepartures(
    Object owner,
    IdentityRecord me,
    List<_Ticket> rows, {
    String? status,
  }) async {
    final profile = appModeOwner;
    bool current() => _membershipSession(owner) && _composeOwner(profile, me);
    final delivered = Set<_Ticket>.identity();
    try {
      if (status == null) {
        await _saveSnapshotSilently(notify: false);
      } else {
        await _persist(status);
      }
      for (final row in rows) {
        if (!current()) return;
        final group = _groupById(row.groupId);
        if (group == null || !_validDeparture(group, me, row)) continue;
        try {
          await _sendGroupLeave(group, row: row);
          delivered.add(row);
        } on Object {
          // A transport failure leaves the exact durable ticket retryable.
        }
      }
      if (!current() || delivered.isEmpty) return;
      final pending = _snapshot.pendingGroupMembershipDeliveries;
      final remaining = [
        for (final row in pending)
          if (!delivered.contains(row)) row,
      ];
      if (remaining.length == pending.length) return;
      _snapshot = _snapshot.copyWith(
        pendingGroupMembershipDeliveries: remaining,
      );
      await _saveSnapshotSilently(notify: false);
    } finally {
      for (final row in rows) {
        _membershipSending[row] = null;
      }
    }
  }

  ContactRecord? _departurePeer(GroupRecord group, String device) {
    final profile = group.memberProfileFor(device);
    final peer = _groupMemberContact(group, device);
    if (peer == null ||
        !peer.canSendOutbound ||
        !group.hasActiveMember(device) ||
        profile == null ||
        profile.publicKeyBase64 != peer.publicKeyBase64 ||
        profile.accountId != peer.accountId ||
        (profile.signingPublicKeyBase64 != null &&
            profile.signingPublicKeyBase64 != peer.signingPublicKeyBase64)) {
      return null;
    }
    return peer;
  }

  Future<void> _sendGroupLeave(GroupRecord group, {_Ticket? row}) async {
    final me = _requireIdentity();
    final profile = appModeOwner;
    final owner = _directInboxOwner;
    final target = row?.targetDeviceId ?? group.ownerDeviceId;
    final peer = _departurePeer(group, target);
    if (peer == null) {
      throw const TransportSendCancelled('Group recipient changed.');
    }
    void check() {
      final current = _groupById(group.groupId);
      final contact = current == null ? null : _departurePeer(current, target);
      if (!_membershipSession(owner) ||
          !_composeOwner(profile, me) ||
          current == null ||
          current.createdAt != group.createdAt ||
          !group.removedDeviceIds.contains(me.deviceId) ||
          contact == null ||
          !peer.sameRecipientAs(contact) ||
          (row == null
              ? !current.hasActiveMember(me.deviceId)
              : (!_snapshot.pendingGroupMembershipDeliveries.contains(row) ||
                    !_validDeparture(current, me, row)))) {
        throw const TransportSendCancelled('Group departure changed.');
      }
    }

    check();
    final envelope = await _crypto.encryptPayloadEnvelope(
      kind: 'group_leave',
      messageId: row?.originalMessageId ?? _randomId('grpleave'),
      conversationId: group.groupId,
      senderAccountId: me.accountId,
      senderDeviceId: me.deviceId,
      recipientDeviceId: target,
      contact: peer,
      plaintext: jsonEncode({
        'version': 1,
        'groupId': group.groupId,
        'membershipVersion': group.membershipVersion,
        'leftDeviceId': me.deviceId,
        'admission': ?row?.departure?.admission,
      }),
      createdAt: _now().toUtc(),
    );
    check();
    await _deliverToContact(
      contact: peer,
      recipientDeviceId: target,
      envelope: envelope,
      beforeHandoff: check,
    );
  }

  Future<void> _handleGroupLeave(RelayEnvelope envelope) async {
    final owner = _directInboxOwner;
    final generation = _contactApprovalGeneration;
    final profile = appModeOwner;
    final me = identity;
    final id = envelope.conversationId;
    final device = envelope.senderDeviceId;
    final group = _groupById(id);
    if (me == null ||
        group == null ||
        !_directInboxCurrent(owner, envelope) ||
        group.localRemovedAt != null ||
        !group.hasActiveMember(me.deviceId) ||
        device == me.deviceId) {
      return;
    }
    final sender = _departurePeer(group, device);
    if (sender == null || sender.accountId != envelope.senderAccountId) return;
    final grant = group.accountOf(device);
    void requireSession() {
      // The inbox survives a same-profile reload. Its signed journal and
      // membership writer do not. Keep this lease for the reopened owner.
      if (!identical(generation, _contactApprovalGeneration)) {
        throw StateError('The profile changed during group departure.');
      }
    }

    bool current() {
      requireSession();
      return _membershipSession(owner) &&
          _directInboxCurrent(owner, envelope) &&
          _composeOwner(profile, me);
    }

    final decoded = await _crypto.decryptMessage(
      contact: sender,
      envelope: envelope,
    );
    if (!current()) return;
    final payload = jsonDecode(decoded);
    if (payload is! Map<String, dynamic> ||
        payload['groupId'] != id ||
        (payload.containsKey('version') && payload['version'] != 1) ||
        (payload.containsKey('leftDeviceId') &&
            payload['leftDeviceId'] != device)) {
      return;
    }
    final revision = payload['membershipVersion'];
    final admission = payload['admission'];
    if (revision != null && (revision is! int || revision < 1)) return;
    if (admission != null &&
        (admission is! String || admission.isEmpty || admission.length > 256)) {
      return;
    }
    final verified = admission != null
        ? await _departureAdmission(group, device)
        : null;
    if (!current()) return;
    if (group.ownerDeviceId == me.deviceId &&
        _groupHistoryService?.loadedMembershipAhead(group) == true) {
      await _adoptMembershipHead(id);
      if (!current()) return;
    }
    final live = _groupById(id);
    if (live == null ||
        live.createdAt != group.createdAt ||
        live.ownerDeviceId != group.ownerDeviceId ||
        live.localRemovedAt != null ||
        !live.hasActiveMember(me.deviceId)) {
      return;
    }
    final peer = _departurePeer(live, device);
    final latest = live.accountOf(device);
    if (peer == null ||
        !sender.sameRecipientAs(peer) ||
        grant?.accountId != latest?.accountId ||
        grant?.accountKeyBase64 != latest?.accountKeyBase64 ||
        grant?.admission != latest?.admission) {
      return;
    }
    final action = groupDeparture(
      current: live.hasActiveMember(device),
      fromOwner:
          live.ownerDeviceId == device ||
          latest?.role == GroupAccountRole.owner,
      account: live.memberAccounts.isNotEmpty,
      bound: admission != null,
      matches: verified != null && verified == admission,
      retry: false,
      departed: false,
      owner: live.ownerDeviceId == me.deviceId,
      version: live.membershipVersion,
      claimed: revision as int?,
    );
    if (action == GroupDeparture.signed) {
      _reachability.noteAnySignal(device, at: envelope.createdAt);
      // The sender retires its ticket on transport acceptance. Do not mark
      // the inbound leave seen until the owner's signed change and retry
      // queue are durable. A failed write must reach the leased inbox.
      await _recordDeparture(
        live,
        device,
        envelope.createdAt,
        expectedAdmission: verified,
      );
      requireSession();
      return;
    }
    if (action != GroupDeparture.legacy) return;
    final updated = _removeDepartingDevice(live, device, envelope.createdAt);
    _upsertGroup(updated);
    _reachability.noteAnySignal(device, at: envelope.createdAt);
    await _persist('${sender.alias} left ${updated.title}.');
    if (!current() || updated.ownerDeviceId != me.deviceId) return;
    _afterProcessing('Group membership update', () async {
      if (!current()) return;
      await _sendGroupMembershipUpdate(
        updated,
        targetDeviceIds: updated.activeMemberDeviceIds
            .where((deviceId) => deviceId != me.deviceId)
            .toList(growable: false),
        reason: 'member_left',
      );
    });
  }
}
