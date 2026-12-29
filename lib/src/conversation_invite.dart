part of 'messenger_controller.dart';

extension _ConversationInvite on MessengerController {
  StateError _inviteChanged() =>
      StateError('Contact request is no longer available.');

  bool _waitingForPairing(ContactRecord? contact) =>
      switch (contact?.pairingState) {
        ContactPairingState.queued ||
        ContactPairingState.sending ||
        ContactPairingState.awaitingAcceptance => true,
        _ => false,
      };

  PendingContactRequest? _pendingRequest(String id) => _snapshot
      .pendingContactRequests
      .where((row) => row.id == id)
      .singleOrNull;

  ContactInvite _pendingInvite(PendingContactRequest request) {
    final invite = ContactInvite.decodePayload(request.invitePayload);
    if (invite.deviceId != request.senderDeviceId ||
        invite.accountId != request.senderAccountId) {
      throw const FormatException('Contact request identity mismatch.');
    }
    return invite;
  }

  Future<String> _requestSafetyNumber(String requestId) async {
    final request = _pendingRequest(requestId);
    if (request == null) throw _inviteChanged();
    final invite = _pendingInvite(request);
    final owner = appModeOwner;
    final me = _requireIdentity();
    final result = await _crypto.deriveSafetyNumber([
      base64Decode(me.publicKeyBase64),
      base64Decode(invite.publicKeyBase64),
    ]);
    if (!_composeOwner(owner, me) ||
        !identical(request, _pendingRequest(requestId))) {
      throw _inviteChanged();
    }
    return result;
  }

  Future<ContactAdditionResult> _approveRequest(
    String id, {
    String? alias,
  }) async {
    final request = _pendingRequest(id);
    if (request == null) {
      throw ArgumentError('Contact request is no longer available.');
    }
    if (_contactApprovalOwner == null || _historyInactive) {
      throw _inviteChanged();
    }
    return _trustInvite(
      invite: _pendingInvite(request),
      alias: alias ?? '',
      request: request,
    );
  }

  Future<ContactAdditionResult> _addInvite({
    required String alias,
    required String payload,
    required String codephrase,
  }) async {
    final me = _requireIdentity();
    final owner = appModeOwner;
    final normalizedPayload = payload.trim();
    final normalizedCodephrase = codephrase.trim();
    late final ContactInvite invite;
    if (normalizedPayload.isNotEmpty) {
      invite = ContactInvite.decodePayload(normalizedPayload);
      // Codephrases come from the compatible (ci6) form of an invite.
      if (normalizedCodephrase.isNotEmpty &&
          !matchesDynamicCodephraseForPayload(
            invite.encodeCompatiblePayload(),
            normalizedCodephrase,
          ) &&
          !matchesDynamicCodephraseForPayload(
            normalizedPayload,
            normalizedCodephrase,
          )) {
        throw ArgumentError(
          'Codephrase mismatch. Clear it and trust the QR invite alone, or compare the current code again.',
        );
      }
    } else {
      if (normalizedCodephrase.isEmpty) {
        throw ArgumentError(
          'Scan a QR / paste a payload, or enter a codephrase.',
        );
      }
      invite = await _resolveInviteByCodephrase(normalizedCodephrase);
    }
    if (!_composeOwner(owner, me)) throw _inviteChanged();
    return _trustInvite(invite: invite, alias: alias);
  }

  Future<ContactAdditionResult> _trustInvite({
    required ContactInvite invite,
    required String alias,
    PendingContactRequest? request,
  }) async {
    final owner = _contactApprovalGeneration;
    final me = _requireIdentity();
    final approval = _contactApprovalOwner;
    final id = invite.deviceId;
    final prior = _contactByDeviceId(id);
    final refusal = _snapshot.contactRemovalTombstones[id];
    bool live() =>
        _composeOwner(owner, me) && identical(approval, _contactApprovalOwner);
    bool current() =>
        live() &&
        identical(prior, _contactByDeviceId(id)) &&
        identical(refusal, _snapshot.contactRemovalTombstones[id]) &&
        (request == null || identical(request, _pendingRequest(request.id)));
    if (invite.version >= 6 && !await _crypto.verifyContactInvite(invite)) {
      throw const FormatException('Contact invite signature is invalid.');
    }
    if (!current()) throw _inviteChanged();
    final safetyNumber = prior == null && id != me.deviceId
        ? await _crypto.deriveSafetyNumber([
            base64Decode(me.publicKeyBase64),
            base64Decode(invite.publicKeyBase64),
          ])
        : null;
    final trustedAt = _now();
    if (!current()) throw _inviteChanged();
    final predecessor = prior == null
        ? _findPossibleContactPredecessor(
            displayName: invite.displayName,
            publicKeyBase64: invite.publicKeyBase64,
          )
        : null;
    final plan = inviteAction(
      request == null ? InviteSource.manual : InviteSource.request,
      current: current(),
      own: id == me.deviceId,
      known: prior != null,
      pinned: prior != null && _invitePinnedTo(invite, prior),
      reconnect: prior != null && _canReviveContact(prior, invite),
      waiting: _waitingForPairing(prior),
      blocked:
          prior != null &&
          (prior.isHiddenDevice ||
              prior.pendingVerification ||
              prior.replacedByDeviceId != null),
      predecessor: predecessor != null,
      requested: request != null,
    );
    switch (plan) {
      case InviteAction.selfInvite:
        throw ArgumentError('This invite belongs to the current device.');
      case InviteAction.duplicate:
        throw ArgumentError('This contact is already trusted.');
      case InviteAction.reconnect:
        return _reviveContact(
          prior!,
          invite: invite,
          alias: alias,
          attemptReciprocalExchange: true,
          recipientKnowsIdentity: request != null,
          approvalGranted: request != null,
          pairingRequestId: request?.pairingId,
          approvalCommitted: (row) =>
              live() &&
              identical(row, _contactByDeviceId(id)) &&
              (request == null || _pendingRequest(request.id) == null),
        );
      case InviteAction.crossed:
        return _crossedInvite(owner, me, prior!, request!);
      case InviteAction.queue:
      case InviteAction.queueForReview:
      case InviteAction.accept:
      case InviteAction.acceptForReview:
        break;
      default:
        throw _inviteChanged();
    }
    // A replacement is saved with no active key until its separate identity review.
    final isPending = plan.review;
    final hints = MessengerController._carrierHintsForContact(invite);
    final contact = ContactRecord(
      accountId: invite.accountId,
      deviceId: invite.deviceId,
      alias: alias.trim().isEmpty ? invite.displayName : alias.trim(),
      displayName: invite.displayName,
      bio: invite.bio,
      relayCapable: invite.relayCapable,
      publicKeyBase64: isPending ? '' : invite.publicKeyBase64,
      routeHints: prunePeerEndpointsByKind(
        invite.routeHints,
        dropLinkScoped: true,
      ),
      safetyNumber: safetyNumber!,
      trustedAt: trustedAt,
      pendingVerification: isPending,
      replacesDeviceId: predecessor?.deviceId,
      unverifiedPublicKeyBase64: isPending ? invite.publicKeyBase64 : null,
      signingPublicKeyBase64: invite.signingPublicKeyBase64,
      irohEndpointId: invite.irohEndpointId,
      capabilities: invite.capabilities,
      transportIdentityVerifiedAt: invite.version >= 6 ? trustedAt : null,
      pairingState: plan.accepted
          ? ContactPairingState.accepted
          : ContactPairingState.queued,
      pairingRequestId: plan.accepted ? request!.pairingId : _randomId('pair'),
      carrierAddresses: hints.carriers,
      bitchatInboxSecret: hints.bitchatInboxSecret,
      matrixAddress: hints.matrixAddress,
      matrixAddressAt: hints.matrixAddress == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    );
    return _storeNewContact(contact, request: request, current: current);
  }

  Future<ContactAdditionResult> _crossedInvite(
    Object owner,
    IdentityRecord me,
    ContactRecord peer,
    PendingContactRequest request,
  ) async {
    bool current() =>
        _composeOwner(owner, me) &&
        identical(peer, _contactByDeviceId(peer.deviceId));
    await _publishVaultDecision(
      current: () =>
          current() && identical(request, _pendingRequest(request.id)),
      apply: (source) => source.copyWith(
        pendingContactRequests: [
          for (final row in source.pendingContactRequests)
            if (!identical(row, request)) row,
        ],
      ),
    );
    if (current()) {
      notifyListeners();
      if (current()) {
        unawaited(
          _sendReciprocalContactExchange(
            peer,
            recipientKnowsIdentity: true,
            pairingRequestId: request.pairingId,
            pairingResponse: 'accepted',
            pairingStillCurrent: current,
          ).catchError((Object _) => false),
        );
      }
    }
    return ContactAdditionResult(
      contact: peer,
      exchangeStatus: ContactExchangeStatus.pendingApproval,
    );
  }

  Future<ContactAdditionResult> _storeNewContact(
    ContactRecord contact, {
    required bool Function() current,
    PendingContactRequest? request,
  }) async {
    final owner = _contactApprovalGeneration;
    final id = contact.deviceId;
    final trace = _nostrRouteDiagnostics;
    if (trace != null && !trace.closed) {
      final address = contact.carrierAddress(TransportKind.nostr);
      final key = address == null
          ? null
          : NostrAddress.tryParse(address)?.publicKey;
      // Zero names contact storage; positive invite ordinals come from the lab.
      if (key != null) trace.pairing(key, invite: 0);
    }
    final readAt = _now();
    if (!current() || _contactByDeviceId(id) != null) throw _inviteChanged();
    final before = _snapshot;
    final chat =
        before.conversations.any(
          (chat) =>
              chat.kind == ConversationKind.direct && chat.peerDeviceId == id,
        )
        ? null
        : ConversationRecord(
            id: _crypto.conversationIdFor(id),
            kind: ConversationKind.direct,
            peerDeviceId: id,
            messages: const [],
            lastReadAt: readAt,
          );
    final reach =
        before.reachabilityRecords.any((entry) => entry.deviceId == id)
        ? null
        : ContactReachabilityRecord(deviceId: id);
    // Retire this exact request in the same snapshot as its contact.
    // Re-adding a device must not create another history or route record.
    final previousRefusal = before.contactRemovalTombstones[id];
    final pending = before.pendingContactRequests;
    _snapshot = before.copyWith(
      contacts: [...before.contacts, contact],
      contactRemovalTombstones: previousRefusal == null
          ? null
          : (Map.of(before.contactRemovalTombstones)..remove(id)),
      conversations: chat == null ? null : [...before.conversations, chat],
      reachabilityRecords: reach == null
          ? null
          : [...before.reachabilityRecords, reach],
      pendingContactRequests: request == null
          ? null
          : [
              for (final row in pending)
                if (!identical(row, request)) row,
            ],
    );
    try {
      await _persist(
        request != null
            ? 'Contact ${contact.alias} accepted. Sending approval over available routes.'
            : 'Contact ${contact.alias} saved. Waiting for the other person to approve the request.',
      );
    } catch (_) {
      // Preserve later removals, replacement contacts and messages. Only
      // reverse the exact optimistic rows created by this invocation.
      if (_ownsPairing(owner) && identical(contact, _contactByDeviceId(id))) {
        final live = _snapshot;
        _snapshot = live.copyWith(
          contacts: [
            for (final row in live.contacts)
              if (!identical(row, contact)) row,
          ],
          conversations: chat == null
              ? null
              : [
                  for (final row in live.conversations)
                    if (!identical(row, chat)) row,
                ],
          reachabilityRecords: reach == null
              ? null
              : [
                  for (final row in live.reachabilityRecords)
                    if (!identical(row, reach)) row,
                ],
          contactRemovalTombstones: previousRefusal == null
              ? null
              : {id: previousRefusal, ...live.contactRemovalTombstones},
          pendingContactRequests:
              request == null ||
                  live.pendingContactRequests.any(
                    (r) => r.id == request.id || r.senderDeviceId == id,
                  ) ||
                  live.contactRemovalTombstones.containsKey(id)
              ? null
              : [...live.pendingContactRequests, request],
        );
      }
      rethrow;
    }
    bool paired() => _currentPairing(owner, contact)?.canSendOutbound == true;
    if (!contact.pendingVerification &&
        _currentPairing(owner, contact) != null) {
      if (request != null && paired()) {
        unawaited(
          _sendReciprocalContactExchange(
            contact,
            recipientKnowsIdentity: true,
            pairingRequestId: request.pairingId,
            pairingResponse: 'accepted',
            pairingStillCurrent: paired,
          ).catchError((Object error) {
            if (paired()) {
              appendDebugLog(
                'Contact approval response remains retryable: $error',
              );
            }
            return false;
          }),
        );
      } else if (request == null) {
        unawaited(_attemptContactPairing(id, force: true));
      }
    }
    return ContactAdditionResult(
      contact: contact,
      exchangeStatus: request != null
          ? ContactExchangeStatus.automatic
          : ContactExchangeStatus.pendingApproval,
    );
  }

  Future<ContactAdditionResult> _requestMemberContact({
    required String groupId,
    required String memberDeviceId,
    String alias = '',
  }) async {
    final me = _requireIdentity();
    final owner = appModeOwner;
    final refusal = _snapshot.contactRemovalTombstones[memberDeviceId];
    final group = _requireGroup(groupId);
    final profile = group.memberProfileFor(memberDeviceId);
    if (memberDeviceId == me.deviceId ||
        profile == null ||
        group.localRemovedAt != null ||
        !group.hasActiveMember(me.deviceId) ||
        !group.hasActiveMember(memberDeviceId) ||
        profile.publicKeyBase64.isEmpty) {
      throw ArgumentError('That person is not a member of this group.');
    }
    if (_contactByDeviceId(memberDeviceId) case final known?) {
      throw ArgumentError('${known.alias} is already a contact.');
    }
    final safetyNumber = await _crypto.deriveSafetyNumber([
      base64Decode(me.publicKeyBase64),
      base64Decode(profile.publicKeyBase64),
    ]);
    final predecessor = _findPossibleContactPredecessor(
      displayName: profile.displayName,
      publicKeyBase64: profile.publicKeyBase64,
    );
    final trustedAt = _now();
    bool current() {
      final live = _groupById(groupId);
      return _composeOwner(owner, me) &&
          live != null &&
          live.createdAt == group.createdAt &&
          live.membershipVersion == group.membershipVersion &&
          live.localRemovedAt == null &&
          live.hasActiveMember(me.deviceId) &&
          live.hasActiveMember(memberDeviceId) &&
          identical(profile, live.memberProfileFor(memberDeviceId)) &&
          identical(
            refusal,
            _snapshot.contactRemovalTombstones[memberDeviceId],
          ) &&
          _contactByDeviceId(memberDeviceId) == null;
    }

    final plan = inviteAction(
      InviteSource.group,
      current: current(),
      own: memberDeviceId == me.deviceId,
      member: profile.deviceId == memberDeviceId,
      predecessor: predecessor != null,
    );
    if (plan != InviteAction.queue && plan != InviteAction.queueForReview) {
      throw _inviteChanged();
    }
    final isPending = plan.review;
    final contact = ContactRecord(
      accountId: profile.accountId,
      deviceId: profile.deviceId,
      alias: alias.trim().isEmpty ? profile.displayName : alias.trim(),
      displayName: profile.displayName,
      bio: profile.bio,
      relayCapable: profile.relayCapable,
      publicKeyBase64: isPending ? '' : profile.publicKeyBase64,
      routeHints: prunePeerEndpointsByKind(profile.routeHints),
      safetyNumber: safetyNumber,
      trustedAt: trustedAt,
      pendingVerification: isPending,
      replacesDeviceId: predecessor?.deviceId,
      unverifiedPublicKeyBase64: isPending ? profile.publicKeyBase64 : null,
      signingPublicKeyBase64: profile.signingPublicKeyBase64,
      irohEndpointId: profile.irohEndpointId,
      capabilities: profile.capabilities,
      featureCapabilities: profile.featureCapabilities,
      featureCapabilityVersion: profile.featureCapabilityVersion,
      pairingState: ContactPairingState.queued,
      pairingRequestId: _randomId('pair'),
      // As the group shows them (the contact exchange after pairing
      // brings the rest).
      carrierAddresses: {
        for (final MapEntry(:key, :value) in profile.carrierAddresses.entries)
          if (key != TransportKind.matrix)
            key: CarrierAddress(
              value: value,
              at: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
            ),
      },
      matrixAddress: profile.carrierAddresses[TransportKind.matrix],
      matrixAddressAt: profile.carrierAddresses[TransportKind.matrix] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    );
    return _storeNewContact(contact, current: current);
  }

  /// Scans existing contacts for one with the same display name (case- /
  /// whitespace-insensitive) but a different identity public key. When such
  /// a match exists, the inbound contact arrives in `pendingVerification`
  /// state and the user must confirm or reject. Returns null when there's
  /// no candidate.
  ContactRecord? _findPossibleContactPredecessor({
    required String displayName,
    required String publicKeyBase64,
  }) {
    final needle = displayName.trim().toLowerCase();
    if (needle.isEmpty) {
      return null;
    }
    ContactRecord? best;
    DateTime? bestTrustedAt;
    for (final candidate in _snapshot.contacts) {
      if (candidate.publicKeyBase64 == publicKeyBase64) {
        continue;
      }
      // Other devices (ours or a contact's) are never replaced by a request.
      if (candidate.isArchived || candidate.isHiddenDevice) {
        continue;
      }
      if (candidate.displayName.trim().toLowerCase() != needle) {
        continue;
      }
      if (bestTrustedAt == null || candidate.trustedAt.isAfter(bestTrustedAt)) {
        best = candidate;
        bestTrustedAt = candidate.trustedAt;
      }
    }
    return best;
  }

  Future<void> _rejectRequest(String requestId) async {
    final request = _pendingRequest(requestId);
    final owner = appModeOwner;
    final me = identity;
    if (request == null || me == null) return;
    final id = request.senderDeviceId;
    final tombstone = ContactRemovalTombstone(
      deviceId: id,
      pairingRequestId: request.id,
      removedAt: _now().toUtc(),
      invitePayload: request.invitePayload,
    );
    final plan = inviteAction(
      InviteSource.decline,
      current: _composeOwner(owner, me) && _contactApprovalOwner != null,
      own: id == me.deviceId,
      requested: identical(request, _pendingRequest(requestId)),
    );
    if (plan != InviteAction.decline) return;
    final prior = _snapshot.contactRemovalTombstones[id];
    _snapshot = _snapshot.copyWith(
      pendingContactRequests: [
        for (final row in _snapshot.pendingContactRequests)
          if (!identical(row, request)) row,
      ],
      contactRemovalTombstones: {
        ..._snapshot.contactRemovalTombstones,
        id: tombstone,
      },
    );
    bool current() =>
        _composeOwner(owner, me) &&
        identical(_snapshot.contactRemovalTombstones[id], tombstone);
    try {
      await _persist('Contact request rejected.');
    } catch (_) {
      if (current() &&
          !_snapshot.pendingContactRequests.any(
            (r) =>
                r.id == request.id ||
                r.senderDeviceId == request.senderDeviceId,
          )) {
        final markers = Map.of(_snapshot.contactRemovalTombstones)..remove(id);
        if (prior != null) markers[id] = prior;
        _snapshot = _snapshot.copyWith(
          pendingContactRequests: [
            ..._snapshot.pendingContactRequests,
            request,
          ],
          contactRemovalTombstones: markers,
        );
      }
      rethrow;
    }
    if (current()) unawaited(_sendPairingResponse(request, 'declined'));
  }

  Future<void> _cancelRequest(String deviceId) async {
    final contact = _contactByDeviceId(deviceId);
    final plan = inviteAction(
      InviteSource.cancel,
      current: !_historyInactive && _contactApprovalOwner != null,
      own: identity?.deviceId == deviceId || contact?.ownDevice == true,
      known: contact != null,
      waiting: _waitingForPairing(contact),
    );
    if (contact == null || plan != InviteAction.cancel) return;
    _contactPairingInFlight.remove(deviceId);
    _replaceContactRecord(
      contact.copyWith(
        pairingState: ContactPairingState.cancelled,
        clearPairingLastAttemptAt: true,
      ),
    );
    await _persist('Contact request cancelled. Queued items remain blocked.');
  }

  Future<void> _sendPairingResponse(
    PendingContactRequest request,
    String response,
  ) async {
    final me = identity;
    final owner = appModeOwner;
    final refusal = _snapshot.contactRemovalTombstones[request.senderDeviceId];
    if (me == null ||
        refusal == null ||
        refusal.pairingRequestId != request.id ||
        refusal.invitePayload != request.invitePayload ||
        response != 'declined') {
      return;
    }
    bool current() =>
        _composeOwner(owner, me) &&
        identical(
          refusal,
          _snapshot.contactRemovalTombstones[request.senderDeviceId],
        );
    try {
      final invite = _pendingInvite(request);
      if (invite.version >= 6 && !await _crypto.verifyContactInvite(invite)) {
        return;
      }
      if (!current()) return;
      final peer = ContactRecord(
        accountId: invite.accountId,
        deviceId: invite.deviceId,
        alias: invite.displayName,
        displayName: invite.displayName,
        bio: invite.bio,
        relayCapable: invite.relayCapable,
        publicKeyBase64: invite.publicKeyBase64,
        routeHints: prunePeerEndpointsByKind(
          invite.routeHints,
          dropLinkScoped: true,
        ),
        safetyNumber: await _crypto.deriveSafetyNumber([
          base64Decode(me.publicKeyBase64),
          base64Decode(invite.publicKeyBase64),
        ]),
        trustedAt: _now().toUtc(),
        signingPublicKeyBase64: invite.signingPublicKeyBase64,
        irohEndpointId: invite.irohEndpointId,
        capabilities: invite.capabilities,
        transportIdentityVerifiedAt: invite.version >= 6 ? _now() : null,
        pairingState: ContactPairingState.accepted,
        pairingRequestId: request.pairingId,
      );
      if (!current()) return;
      await _sendReciprocalContactExchange(
        peer,
        recipientKnowsIdentity: true,
        pairingRequestId: request.pairingId,
        pairingResponse: response,
        pairingStillCurrent: current,
      );
    } catch (error) {
      if (!current()) return;
      appendDebugLog('Could not send contact pairing response: $error');
    }
  }
}
