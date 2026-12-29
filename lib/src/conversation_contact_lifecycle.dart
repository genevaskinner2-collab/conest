part of 'messenger_controller.dart';

extension _ConversationContactLifecycle on MessengerController {
  bool _ownsPairing(Object owner) =>
      !_disposed && identical(owner, _contactApprovalGeneration);

  ContactRecord? _currentPairing(Object owner, ContactRecord peer) {
    if (!_ownsPairing(owner)) return null;
    final live =
        _indexedContactByDeviceId(peer.deviceId) ??
        _contactByDeviceId(peer.deviceId);
    return live != null &&
            peer.sameRecipientAs(live) &&
            peer.pairingRequestId == live.pairingRequestId
        ? live
        : null;
  }

  ContactLifecycle _contactPlan(
    ContactRecord peer, {
    bool pinned = false,
    bool current = false,
    bool retiredId = false,
    bool force = false,
    bool afterRevival = false,
    Duration? sinceAttempt,
  }) => ContactLifecycle.decide(
    switch (peer.pairingState) {
      ContactPairingState.declined ||
      ContactPairingState.cancelled => PairingPhase.closed,
      ContactPairingState.accepted => PairingPhase.active,
      _ => PairingPhase.waiting,
    },
    removed: peer.remoteRemovedAt != null,
    blocked: peer.pendingVerification || peer.replacedByDeviceId != null,
    own: peer.ownDevice,
    pinned: pinned,
    current: current,
    retiredId: retiredId,
    force: force,
    afterRevival: afterRevival,
    sinceAttempt: sinceAttempt,
  );

  bool _canReviveContact(ContactRecord contact, ContactInvite invite) =>
      _contactPlan(contact, pinned: _invitePinnedTo(invite, contact)).revive;

  Future<void> _removeContact(
    String deviceId, {
    required bool notifyPeer,
  }) async {
    final owner = _contactApprovalGeneration;
    final me = identity;
    if (_disposed ||
        me == null ||
        deviceId.isEmpty ||
        deviceId == me.deviceId) {
      return;
    }
    final removed = _contactByDeviceId(deviceId);
    final removedAt = _now().toUtc();
    if (!_ownsPairing(owner)) return;
    bool direct(ConversationRecord chat) =>
        chat.kind == ConversationKind.direct && chat.peerDeviceId == deviceId;
    final attachmentIds = <String>{
      for (final conversation in _snapshot.conversations)
        if (direct(conversation))
          for (final message in conversation.messages)
            if (message.attachment != null) message.attachment!.id,
    };
    // The contact's other devices go with it.
    final leaving = {
      deviceId,
      for (final contact in _snapshot.contacts)
        if (contact.accountAnchorDeviceId == deviceId) contact.deviceId,
    };
    _pendingRouteUpdateProbes.retire(leaving);
    for (final id in leaving) {
      _heartbeatFlights.remove(id);
      _peerAvailability.retire(id);
      _carrierRefreshAskedAt.remove(id);
      _carrierRefreshAskedDigest.remove(id);
      _stagedAttachments.remove(id);
      _contactPairingInFlight.remove(id);
      _removalNoticesAt.remove(id);
    }
    if (_carriedPairs.isNotEmpty ||
        _snapshot.pendingForwards.isNotEmpty ||
        _forwardReturnPaths.isNotEmpty) {
      _withdrawForwards(leaving.contains, destinations: true);
    }
    final contacts = _snapshot.contacts
        .where((contact) => !leaving.contains(contact.deviceId))
        .toList();
    final conversations = _snapshot.conversations
        .where((conversation) => !direct(conversation))
        .toList();
    // An attachment can still be referenced in Saved or a group.
    if (attachmentIds.isNotEmpty) {
      for (final conversation in conversations) {
        if (attachmentIds.isEmpty) break;
        for (final message in conversation.messages) {
          if (message.attachment case final attachment?) {
            attachmentIds.remove(attachment.id);
            if (attachmentIds.isEmpty) break;
          }
        }
      }
    }
    _snapshot = _snapshot.copyWith(
      contacts: contacts,
      conversations: conversations,
      contactProposals: _retireContactDrafts(_snapshot, leaving),
      // Removing an account also retires its companion devices' inboxes.
      parkedUnreadable: [
        for (final entry in _snapshot.parkedUnreadable)
          if (!leaving.contains(entry.senderDeviceId)) entry,
      ],
      heldUnverifiedEnvelopes: [
        for (final entry in _snapshot.heldUnverifiedEnvelopes)
          if (!leaving.contains(entry.senderDeviceId)) entry,
      ],
      contactRemovalTombstones: <String, ContactRemovalTombstone>{
        ..._snapshot.contactRemovalTombstones,
        // Another sibling can know a linked device as the primary contact.
        // Keep a local refusal for every device actually removed. Only the
        // main contact can issue a removal notice or a repair withdrawal.
        for (final id in leaving)
          if (id != deviceId &&
              !_snapshot.contactRemovalTombstones.containsKey(id))
            id: ContactRemovalTombstone(deviceId: id, removedAt: removedAt),
        if (removed != null)
          removed.deviceId: ContactRemovalTombstone(
            deviceId: removed.deviceId,
            pairingRequestId: removed.pairingRequestId,
            repairFingerprint: _removalFingerprint(removed),
            removedAt: removedAt,
            // Kept to tell the peer again if this notice is lost.
            contact: notifyPeer ? removed : null,
          ),
      },
    );
    final marker = _snapshot.contactRemovalTombstones[deviceId];
    bool stillRemoved() =>
        _ownsPairing(owner) &&
        marker != null &&
        identical(marker, _snapshot.contactRemovalTombstones[deviceId]) &&
        _contactByDeviceId(deviceId) == null;
    for (final id in leaving) {
      _reachability.remove(id);
      _cable?.forgetDevice(id);
      _quietChecks.forget(id);
      _lanProbedAt.remove(id);
      if (_reportedLinks.forget(id)) _networkHistoryChanged = true;
    }
    for (final attachmentId in attachmentIds) {
      _outboundRetryTimers.remove(attachmentId)?.cancel();
      final outbound = _outboundAttachments.remove(attachmentId);
      final inbound = _inboundAttachments.remove(attachmentId);
      inbound?.retryTimer?.cancel();
      _assembledAttachments.remove(attachmentId);
      _removeTransferSession(attachmentId);
      unawaited(
        _deleteAttachmentArtifacts(
          attachmentId,
          inbound: inbound,
          outbound: outbound,
        ),
      );
    }
    _routeHealthTracker.healthMap.removeWhere((key, _) {
      final contact = removed;
      if (contact == null) {
        return false;
      }
      return contact.routeHints.any((route) => route.routeKey == key);
    });
    await _persist(
      removed == null || !notifyPeer
          ? 'Contact removed.'
          : 'Contact removed locally. Sending a removal notice in the background.',
    );
    if (removed == null || !stillRemoved()) return;
    // The notice uses the old session. A new pairing or a shared group
    // must keep its session even if transport completion was delayed.
    Future<void> finish() async {
      if (notifyPeer) await _sendContactRemoval(removed);
      if (stillRemoved() && !_sharesActiveGroup(deviceId)) {
        await _ratchet?.forget(ratchetPeerId(removed));
      }
    }

    unawaited(
      finish().catchError((Object error) {
        if (stillRemoved()) {
          appendDebugLog('Contact removal cleanup failed: $error');
        }
      }),
    );
  }

  /// Adds [contact] again after it removed us, or after a declined or
  /// cancelled request: same keys, so the record and its history stay.
  Future<ContactAdditionResult> _reviveContact(
    ContactRecord contact, {
    required ContactInvite invite,
    required String alias,
    required bool attemptReciprocalExchange,
    required bool recipientKnowsIdentity,
    required bool approvalGranted,
    String? pairingRequestId,
    bool Function(ContactRecord)? approvalCommitted,
  }) async {
    final owner = _contactApprovalGeneration;
    final retired = [
      ...contact.retiredPairingRequestIds,
      ?contact.pairingRequestId,
    ];
    final hints = MessengerController._carrierHintsForContact(invite);
    final revived = contact.copyWith(
      revivedAt: _now().toUtc(),
      carrierAddresses: {...hints.carriers, ...contact.carrierAddresses},
      // The new invite's secret, or none: an old one has likely expired.
      bitchatInboxSecret: hints.bitchatInboxSecret,
      clearBitchatInboxSecret: hints.bitchatInboxSecret == null,
      matrixAddress: contact.matrixAddress ?? hints.matrixAddress,
      retiredPairingRequestIds: retired.length > 8
          ? retired.sublist(retired.length - 8)
          : retired,
      alias: alias.trim().isEmpty ? null : alias.trim(),
      displayName: invite.displayName,
      routeHints: prunePeerEndpointsByKind(
        invite.routeHints,
        dropLinkScoped: true,
      ),
      clearRemoteRemovedAt: true,
      pairingState: approvalGranted
          ? ContactPairingState.accepted
          : ContactPairingState.queued,
      pairingRequestId: approvalGranted ? pairingRequestId : _randomId('pair'),
      clearPairingRequestId: approvalGranted && pairingRequestId == null,
      clearPairingLastAttemptAt: true,
    );
    if (!_ownsPairing(owner) ||
        !identical(contact, _contactByDeviceId(contact.deviceId))) {
      throw StateError('Contact request is no longer available.');
    }
    _contactPairingInFlight.remove(contact.deviceId);
    _removalNoticesAt.remove(contact.deviceId);
    _replaceContactRecord(revived);
    _retireContactSignals(revived.deviceId);
    if (approvalGranted) _dropPendingRequestsFrom(revived.deviceId);
    _snapshot = _snapshot.copyWith(
      contactRemovalTombstones: Map.of(_snapshot.contactRemovalTombstones)
        ..remove(revived.deviceId),
      reachabilityRecords: [
        ..._snapshot.reachabilityRecords,
        if (!_snapshot.reachabilityRecords.any(
          (record) => record.deviceId == revived.deviceId,
        ))
          ContactReachabilityRecord(deviceId: revived.deviceId),
      ],
    );
    _conversationFor(revived.deviceId);
    await _persist(
      approvalGranted
          ? 'Reconnected with ${revived.alias}.'
          : 'Asking ${revived.alias} to reconnect.',
    );
    final approvedStillCurrent =
        _currentPairing(owner, revived) != null &&
        (approvalCommitted == null || approvalCommitted(revived));
    if (approvedStillCurrent && attemptReciprocalExchange) {
      if (approvalGranted) {
        unawaited(
          _sendReciprocalContactExchange(
            revived,
            recipientKnowsIdentity: recipientKnowsIdentity,
            pairingRequestId: pairingRequestId,
            pairingResponse: 'accepted',
          ).catchError((Object error) {
            appendDebugLog('Reconnect approval not sent yet: $error');
            return false;
          }),
        );
        _contactAccepted(revived);
      } else {
        unawaited(_attemptContactPairing(revived.deviceId, force: true));
      }
    }
    return ContactAdditionResult(
      contact: revived,
      exchangeStatus: approvalGranted
          ? ContactExchangeStatus.automatic
          : ContactExchangeStatus.pendingApproval,
    );
  }

  Future<void> _retryContactPairingNow(String deviceId) async {
    final owner = _contactApprovalGeneration;
    var contact = _contactByDeviceId(deviceId);
    if (_disposed || contact == null) return;
    if (_contactPlan(contact).restart) {
      _contactPairingInFlight.remove(deviceId);
      contact = contact.copyWith(
        pairingState: ContactPairingState.queued,
        pairingRequestId: _randomId('pair'),
        retiredPairingRequestIds: [
          ...contact.retiredPairingRequestIds.reversed
              .take(7)
              .toList()
              .reversed,
          ?contact.pairingRequestId,
        ],
        revivedAt: _now().toUtc(),
        pairingAttempts: 0,
        clearPairingLastAttemptAt: true,
      );
      _replaceContactRecord(contact);
      _retireContactSignals(contact.deviceId);
      await _saveSnapshotSilently(notify: true);
      if (_currentPairing(owner, contact) == null) return;
    }
    await _attemptContactPairing(deviceId, force: true);
  }

  void _schedulePendingContactPairingRetries({bool force = false}) {
    for (final contact in _snapshot.contacts) {
      if (contact.pairingState == ContactPairingState.accepted ||
          !_retryDue(contact, force)) {
        continue;
      }
      unawaited(_attemptContactPairing(contact.deviceId, force: force));
    }
  }

  bool _retryDue(ContactRecord contact, bool force) {
    final last = contact.pairingLastAttemptAt;
    return _contactPlan(
      contact,
      force: force,
      sinceAttempt: last == null || force ? null : _now().difference(last),
    ).retry;
  }

  Future<bool> _attemptContactPairing(
    String deviceId, {
    bool force = false,
  }) async {
    if (_disposed || _contactPairingInFlight.containsKey(deviceId)) {
      return false;
    }
    final owner = _contactApprovalGeneration;
    final attempt = _contactPairingInFlight[deviceId] = Object();
    try {
      final peer = _contactByDeviceId(deviceId);
      if (peer == null || !_retryDue(peer, force)) return false;
      final requestId = peer.pairingRequestId ?? _randomId('pair');
      final contact = peer.copyWith(
        pairingState: ContactPairingState.sending,
        pairingRequestId: requestId,
        pairingLastAttemptAt: _now(),
        pairingAttempts: peer.pairingAttempts + 1,
      );
      bool active() => identical(_contactPairingInFlight[deviceId], attempt);
      ContactRecord? sending() {
        if (!active()) return null;
        final row = _currentPairing(owner, contact);
        return row != null &&
                row.canComposeOutbound &&
                row.pairingState == ContactPairingState.sending
            ? row
            : null;
      }

      if (!active() || !identical(peer, _currentPairing(owner, peer))) {
        return false;
      }
      _replaceContactRecord(contact);
      await _saveSnapshotSilently(notify: true);
      if (sending() == null) return false;
      var sent = false;
      try {
        sent = await _sendReciprocalContactExchange(
          contact,
          pairingRequestId: requestId,
          beforePairingHandoff: () {
            if (sending() == null) {
              throw const TransportSendCancelled(
                'Contact request is no longer active.',
              );
            }
          },
        );
      } catch (error) {
        if (sending() != null) {
          appendDebugLog('Contact pairing send remains queued: $error');
        }
      }
      final current = sending();
      if (current == null) return sent;
      _replaceContactRecord(
        current.copyWith(
          pairingState: sent
              ? ContactPairingState.awaitingAcceptance
              : ContactPairingState.queued,
        ),
      );
      await _saveSnapshotSilently(notify: true);
      return sent;
    } finally {
      if (identical(attempt, _contactPairingInFlight[deviceId])) {
        _contactPairingInFlight.remove(deviceId);
      }
    }
  }

  Future<bool> _sendContactRemoval(ContactRecord contact) async {
    final owner = _contactApprovalGeneration;
    final id = contact.deviceId;
    final marker = _snapshot.contactRemovalTombstones[id];
    bool current() =>
        _ownsPairing(owner) &&
        marker != null &&
        identical(marker.contact, contact) &&
        identical(marker, _snapshot.contactRemovalTombstones[id]) &&
        _contactByDeviceId(id) == null;
    if (!current()) return false;
    try {
      final me = _requireIdentity();
      final removedAt = DateTime.now().toUtc();
      final removal = await _crypto.encryptPayloadEnvelope(
        kind: 'contact_remove',
        messageId: _randomId('rm'),
        conversationId: _crypto.conversationIdFor(contact.deviceId),
        senderAccountId: me.accountId,
        senderDeviceId: me.deviceId,
        recipientDeviceId: contact.deviceId,
        contact: contact,
        plaintext: jsonEncode({
          'removedDeviceId': contact.deviceId,
          'removedAt': removedAt.toIso8601String(),
          if (contact.pairingRequestId != null)
            'pairingRequestId': contact.pairingRequestId,
        }),
        createdAt: removedAt,
      );
      if (!current()) return false;
      await _deliverToContact(
        beforeHandoff: () {
          if (!current()) {
            throw const TransportSendCancelled(
              'Contact removal is no longer active.',
            );
          }
        },
        contact: contact,
        recipientDeviceId: contact.deviceId,
        envelope: removal,
      );
      return current();
    } catch (_) {
      return false;
    }
  }

  /// Authenticated traffic from a contact still waiting for approval: only
  /// a device that accepted sends it, so a lost acceptance is implied.
  void _acceptedByTraffic(ContactRecord contact, {DateTime? sentAt}) {
    if (contact.pairingState == ContactPairingState.accepted) return;
    final current = _currentPairing(_contactApprovalGeneration, contact);
    if (current == null) return;
    final revived = current.revivedAt;
    if (!_contactPlan(
      current,
      current: current.pairingState == contact.pairingState,
      afterRevival:
          revived == null || sentAt == null || sentAt.isAfter(revived),
    ).acceptTraffic) {
      return;
    }
    final accepted = current.copyWith(
      pairingState: ContactPairingState.accepted,
      clearPairingLastAttemptAt: true,
    );
    _replaceContactRecord(accepted);
    appendDebugLog(
      '${accepted.alias} is writing to us: their acceptance is implied.',
    );
    unawaited(_saveSnapshotSilently(notify: true));
    _contactAccepted(accepted);
  }

  /// Retire the address after the notice window. The refusal remains.
  void _pruneRemovalTombstones() {
    final now = _now();
    final source = _snapshot.contactRemovalTombstones;
    Map<String, ContactRemovalTombstone>? pruned;
    for (final MapEntry(:key, :value) in source.entries) {
      if (value.contact == null ||
          ContactLifecycle.notice(
                retained: true,
                bound: false,
                groupTraffic: false,
                sharedControl: false,
                age: now.difference(value.removedAt),
                window: ContactRemovalTombstone.noticeWindow,
              ) !=
              RemovalNotice.prune) {
        continue;
      }
      (pruned ??= Map.of(source))[key] = value.withoutContact();
      _removalNoticesAt.remove(key);
    }
    if (pruned != null) {
      _snapshot = _snapshot.copyWith(contactRemovalTombstones: pruned);
    }
  }

  void _answerRemovedSender(RelayEnvelope envelope) {
    final id = envelope.senderDeviceId;
    final marker = _snapshot.contactRemovalTombstones[id];
    final removed = marker?.contact;
    if (marker == null || removed == null) return;
    final now = _now();
    final last = _removalNoticesAt[id];
    final decision = ContactLifecycle.notice(
      retained: true,
      bound:
          removed.deviceId == id &&
          removed.accountId == envelope.senderAccountId,
      groupTraffic: envelope.kind.startsWith('group_'),
      sharedControl:
          (envelope.kind.startsWith('ratchet_') || envelope.kind == 'ack') &&
          _sharesActiveGroup(id),
      age: now.difference(marker.removedAt),
      window: ContactRemovalTombstone.noticeWindow,
      sinceReply: last == null ? null : now.difference(last),
    );
    if (decision != RemovalNotice.repeat || _contactByDeviceId(id) != null) {
      return;
    }
    _removalNoticesAt[id] = now;
    appendDebugLog('Repeating the removal notice to ${removed.alias}.');
    unawaited(_sendContactRemoval(removed));
  }

  Future<void> _handleContactRemoval(RelayEnvelope envelope) async {
    final contact = _contactByDeviceId(envelope.senderDeviceId);
    // Own devices leave the account by revocation, not removal.
    final owner = _contactApprovalGeneration;
    if (contact == null ||
        contact.ownDevice ||
        envelope.recipientDeviceId != identity?.deviceId ||
        envelope.senderAccountId != contact.accountId ||
        envelope.conversationId !=
            _crypto.conversationIdFor(contact.deviceId)) {
      return;
    }
    final decoded = jsonDecode(
      await _crypto.decryptMessage(contact: contact, envelope: envelope),
    );
    if (decoded is! Map<String, dynamic> ||
        decoded['removedDeviceId'] != identity?.deviceId) {
      return;
    }
    final live = _currentPairing(owner, contact);
    if (live == null || live.remoteRemovedAt != null) return;
    final noticeRequestId = decoded['pairingRequestId'];
    if (noticeRequestId != null && noticeRequestId is! String) return;
    // Simultaneous requests can have different IDs. Only a retired
    // pairing is known to be stale.
    if (!_contactPlan(
      live,
      current: true,
      retiredId:
          noticeRequestId != null &&
          live.retiredPairingRequestIds.contains(noticeRequestId),
    ).archive) {
      return;
    }
    final removedAt =
        DateTime.tryParse(decoded['removedAt'] as String? ?? '')?.toUtc() ??
        envelope.createdAt.toUtc();
    final index = _snapshot.contacts.indexWhere(
      (candidate) => candidate.deviceId == contact.deviceId,
    );
    if (index < 0) return;
    final contacts = List<ContactRecord>.from(_snapshot.contacts);
    contacts[index] = live.copyWith(remoteRemovedAt: removedAt);
    _contactPairingInFlight.remove(live.deviceId);
    _retireContactSignals(live.deviceId);
    _withdrawForwards((id) => id == contact.deviceId, destinations: true);
    _snapshot = _snapshot.copyWith(contacts: contacts);
    _reviewRetainedPermissions(peerId: contact.deviceId);
    _reachability.remove(contact.deviceId);
    await _persist(
      '${contact.alias} removed you. The conversation remains archived locally.',
    );
  }
}
