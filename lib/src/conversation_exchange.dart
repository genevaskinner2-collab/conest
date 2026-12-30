part of 'messenger_controller.dart';

extension _ConversationExchange on MessengerController {
  Future<bool> _sendReciprocalContactExchange(
    ContactRecord contact, {
    bool recipientKnowsIdentity = false,
    bool requestPeerCapabilities = false,
    String? pairingRequestId,
    String? pairingResponse,
    bool Function()? pairingStillCurrent,
    bool withdrawing = false,
    void Function()? beforePairingHandoff,
  }) async {
    final fields = exchangeFields(
      response: pairingResponse,
      known: recipientKnowsIdentity,
      own: contact.ownDevice,
    );
    if (!contact.canComposeOutbound || fields == null) return false;
    final withdrawals = _groupAddressWithdrawals;
    final owner = _contactApprovalGeneration;
    final timings = _contactTimings;
    final me = _requireIdentity();
    bool active() =>
        _composeOwner(owner, me) &&
        conestActive &&
        pairingStillCurrent?.call() != false;
    if (!active()) return false;
    final invitePayload = (await _inviteForIdentity(me)).encodePayload();
    if (!active()) return false;
    final requestId = pairingResponse == null
        ? pairingRequestId ?? contact.pairingRequestId
        : pairingRequestId;
    // A first request also carries the invite with signed carrier hints
    // (older builds ignore the field), so the answer can come back over a
    // carrier.
    final carrierInvite = recipientKnowsIdentity
        ? null
        : await _sharedInvite(me);
    if (!active()) return false;
    final groupAddresses = fields.profile
        ? _ownGroupCarrierAddresses()
        : const <TransportKind, String>{};
    final directAddresses = fields.profile
        ? _ownCarrierAddressesFor(contact, me.connectivity)
        : const <String, String>{};
    final matrix = fields.profile ? _ownMatrixAddressFor(contact, me) : null;

    final advertised = _capabilityNamesFor(contact);
    final privatePath =
        recipientKnowsIdentity &&
            pairingResponse == null &&
            fields.profile &&
            fields.capabilities
        ? _privatePathOffer(contact)
        : null;
    if (!fields.capabilities) {
      advertised.removeWhere(
        (name) =>
            name == ApplicationCapability.ownContactRepairV1.name ||
            name == ApplicationCapability.ownContactMutationV1.name ||
            name == ApplicationCapability.ownHistoryRequestV1.name ||
            name == ApplicationCapability.ownHistoryWindowV1.name,
      );
    }
    // A profile may wait for a route or an account's sending limit. A
    // withdrawal must also stop old copies that have not left this device.
    void checkProfile() {
      final current = identity;
      // A decline or cancellation can address someone outside the list.
      final peer = pairingResponse == null || pairingResponse == 'accepted'
          ? _indexedContactByDeviceId(contact.deviceId)
          : contact;
      if (!active() ||
          current == null ||
          peer == null ||
          !peer.canComposeOutbound ||
          (contact.canSendOutbound && !peer.canSendOutbound) ||
          !contact.sameRecipientAs(peer) ||
          peer.accountId != contact.accountId ||
          peer.pairingRequestId != contact.pairingRequestId ||
          peer.signingPublicKeyBase64 != contact.signingPublicKeyBase64 ||
          peer.publicKeyBase64 != contact.publicKeyBase64 ||
          peer.ownDevice != contact.ownDevice ||
          (fields.profile &&
              peer.ownDevice &&
              !identical(
                peer.routing.privateHolder,
                contact.routing.privateHolder,
              )) ||
          (privatePath != null && !privatePath.current()) ||
          (fields.profile &&
              peer.ownDevice &&
              (_contactTrial || _historyIdTrial) &&
              !listEquals(advertised, _capabilityNamesFor(peer))) ||
          (fields.profile &&
              (!identical(me.accountDeviceList, current.accountDeviceList) ||
                  !mapEquals(groupAddresses, _ownGroupCarrierAddresses()) ||
                  !mapEquals(
                    directAddresses,
                    _ownCarrierAddressesFor(peer, current.connectivity),
                  ) ||
                  matrix != _ownMatrixAddressFor(peer, current)))) {
        throw const TransportSendCancelled('Carrier profile changed.');
      }
    }

    final structuredPayload = jsonEncode({
      'exchangeVersion': 2,
      if (privatePath != null) 'privatePathV1': privatePath.carriers,
      'invitePayload': invitePayload,
      if (carrierInvite != null && carrierInvite.hasSignedCarrierHints)
        'carrierInvite': carrierInvite.encodePayload(),
      'pairingRequestId': ?requestId,
      if (fields.capabilities || fields.bare) ...{
        'featureCapabilityVersion': 1,
        'featureCapabilities': advertised,
        'requestPeerCapabilities': requestPeerCapabilities,
      },
      'pairingResponse': ?pairingResponse,
      // Only peers that already know this identity read it (authenticated).
      if (matrix != null) 'matrixAddress': _ownMatrixAddress!.toJson(),
      // Every carrier this device can be reached on for this contact; a
      // carrier missing here tells the contact to stop using it.
      if (fields.profile) 'carrierAddresses': directAddresses,
      // Pairings this device left behind with them (it added them again):
      // a contact still on one of those ids moves to the current one.
      if (fields.profile && contact.retiredPairingRequestIds.isNotEmpty)
        'retiredPairingRequestIds': contact.retiredPairingRequestIds,
      // This identity's account key and devices (M29), to known contacts.
      if (fields.profile && me.accountDeviceList != null)
        'account': {
          if (me.accountUpgrade != null) 'upgrade': me.accountUpgrade,
          'devices': me.accountDeviceList,
        },
      // What members of groups we share may learn (the group owner passes
      // it on in our member profile).
      if (fields.profile)
        'groupCarrierAddresses': {
          for (final MapEntry(:key, :value) in groupAddresses.entries)
            key.name: value,
        },
    });
    final payloads = fields.bare
        ? <String>[structuredPayload, invitePayload]
        : <String>[structuredPayload];
    var delivered = false;
    for (final payload in payloads) {
      if (!active()) return delivered;
      // Bootstrap is an untrusted v1 request because the recipient may not
      // know our public key yet. It has no effects until explicit approval.
      final exchange = recipientKnowsIdentity
          ? await _crypto.encryptPayloadEnvelope(
              kind: 'contact_exchange',
              messageId: _randomId('xchg'),
              conversationId: 'contact-exchange-${contact.deviceId}',
              senderAccountId: me.accountId,
              senderDeviceId: me.deviceId,
              recipientDeviceId: contact.deviceId,
              contact: contact,
              plaintext: payload,
              // Receivers validate freshness against the injected clock.
              createdAt: _now().toUtc(),
            )
          : RelayEnvelope(
              protocolVersion: 1,
              kind: 'contact_exchange',
              messageId: _randomId('xchg'),
              conversationId: 'contact-exchange-${contact.deviceId}',
              senderAccountId: me.accountId,
              senderDeviceId: me.deviceId,
              recipientDeviceId: contact.deviceId,
              createdAt: _now().toUtc(),
              payloadBase64: base64Encode(utf8.encode(payload)),
            );
      if (!active()) return delivered;
      final attempt = timings?.begin(
        !recipientKnowsIdentity
            ? ContactOperation.requestDelivery
            : pairingResponse != null
            ? ContactOperation.answerDelivery
            : ContactOperation.profileDelivery,
      );
      try {
        await _deliverToContact(
          contact: contact,
          recipientDeviceId: contact.deviceId,
          envelope: exchange,
          beforeHandoff: () {
            checkProfile();
            beforePairingHandoff?.call();
          },
          irohFirst: true,
        );
        delivered = true;
        if (active() &&
            fields.profile &&
            identical(payload, structuredPayload)) {
          withdrawals.remove(contact.deviceId);
        }
      } on TransportSendCancelled {
        return delivered;
      } catch (error) {
        if (!active()) return delivered;
        if (withdrawing && identical(payload, structuredPayload)) {
          withdrawals[contact.deviceId] = (
            key: contact.publicKeyBase64,
            signing: contact.signingPublicKeyBase64,
            pairing: contact.pairingRequestId,
          );
        }
        // A later authenticated profile exchange can retry failed updates.
        // Said in the log: a pairing request that never arrives (device lab,
        // contacts added back over LAN and Iroh) left no trace here.
        appendDebugLog(
          'contact_exchange to ${contact.alias} not delivered'
          '${pairingResponse == null ? '' : ' ($pairingResponse)'}: '
          '${_boundedLogValue('$error', 200)}',
        );
      } finally {
        attempt?.finish();
      }
    }
    return delivered;
  }

  Future<bool> _handleContactExchange(
    RelayEnvelope envelope,
    ContactObservation? timing,
  ) async {
    final owner = appModeOwner;
    final me = identity;
    final inbox = _directInboxOwner;
    if (me == null) return false;
    bool ownsProfile() =>
        _composeOwner(owner, me) && _directInboxCurrent(inbox, envelope);
    if (!ownsProfile()) return false;
    await _processContactExchange(envelope, timing, ownsProfile);
    return ownsProfile();
  }

  Future<void> _processContactExchange(
    RelayEnvelope envelope,
    ContactObservation? timing,
    bool Function() ownsProfile,
  ) async {
    final existing = _contactByDeviceId(envelope.senderDeviceId);
    final refusal = _snapshot.contactRemovalTombstones[envelope.senderDeviceId];
    var expectedId = existing?.pairingRequestId;
    var bound = existing;
    bool samePairing() {
      if (!ownsProfile() ||
          !identical(
            refusal,
            _snapshot.contactRemovalTombstones[envelope.senderDeviceId],
          )) {
        return false;
      }
      final live = _contactByDeviceId(envelope.senderDeviceId);
      if (existing == null) return live == null;
      return live != null &&
          !live.pendingVerification &&
          bound!.sameRecipientAs(live) &&
          existing.ownDevice == live.ownDevice &&
          existing.accountAnchorDeviceId == live.accountAnchorDeviceId &&
          expectedId == live.pairingRequestId &&
          existing.remoteRemovedAt == live.remoteRemovedAt &&
          existing.replacedByDeviceId == live.replacedByDeviceId &&
          (existing.pairingState == live.pairingState ||
              (_waitingForPairing(existing) &&
                  (_waitingForPairing(live) || live.canSendOutbound)));
    }

    String payload;
    String? pairingRequestId;
    String? pairingResponse;
    List<ApplicationCapability>? featureCapabilities;
    var featureCapabilityVersion = 0;
    var requestPeerCapabilities = false;
    void Function(int, DateTime)? pathHint;
    int? offersPath;
    // Only an authenticated structured exchange can set or clear the
    // contact's Matrix carrier address.
    var matrixAddressAdvertised = false;
    String? peerMatrixAddress;
    // Null when the peer predates carrier address maps: its other carrier
    // addresses then stay as they are.
    Map<TransportKind, String>? peerCarrierAddresses;
    Set<String> peerRetiredRequestIds = const {};
    Map<TransportKind, String>? peerGroupCarrierAddresses;
    // Their account key and device list (M29), read only from an
    // authenticated exchange.
    Object? accountStatement;
    if (envelope.protocolVersion == 1) {
      if (existing?.pendingVerification == true) return;
      final rawPayload = envelope.payloadBase64;
      if (rawPayload == null || rawPayload.isEmpty) return;
      payload = utf8.decode(base64Decode(rawPayload));
      try {
        final wrapper = jsonDecode(payload);
        if (wrapper is Map<String, dynamic> &&
            wrapper['exchangeVersion'] == 2) {
          final invitePayload = wrapper['invitePayload'];
          final requestId = wrapper['pairingRequestId'];
          if (invitePayload is! String ||
              (requestId != null &&
                  (requestId is! String ||
                      requestId.isEmpty ||
                      requestId.length > 128))) {
            return;
          }
          timing?.enter(ContactStage.carrierInvite);
          payload =
              await _matchingCarrierInvite(
                invitePayload,
                wrapper['carrierInvite'],
              ) ??
              invitePayload;
          timing?.enter(ContactStage.other);
          pairingRequestId = requestId as String?;
        }
      } on FormatException {
        // Older peers send a bare signed invite.
      }
    } else {
      if (existing == null || existing.pendingVerification) return;
      pathHint = _privatePathReceipt(existing);
      timing?.enter(ContactStage.decrypt);
      payload = await _crypto.decryptMessage(
        contact: existing,
        envelope: envelope,
      );
      timing?.enter(ContactStage.other);
      try {
        final decodedExchange = jsonDecode(payload);
        if (decodedExchange is Map<String, dynamic> &&
            decodedExchange.containsKey('exchangeVersion')) {
          // Versions only grow additively: newer peers keep these fields and
          // their meaning, and an incompatible change must use new field
          // names. Accept any version >= 1 so profile and route updates from
          // newer builds are not dropped. Capability names carry their own
          // feature versions; unknown names are ignored.
          final exchangeVersion = decodedExchange['exchangeVersion'];
          if (exchangeVersion is! int || exchangeVersion < 1) return;
          final invitePayload = decodedExchange['invitePayload'];
          final version = decodedExchange['featureCapabilityVersion'];
          final capabilities = decodedExchange['featureCapabilities'];
          final request = decodedExchange['requestPeerCapabilities'];
          final requestId = decodedExchange['pairingRequestId'];
          final response = decodedExchange['pairingResponse'];
          if (invitePayload is! String ||
              version != null && (version is! int || version < 1) ||
              capabilities != null &&
                  (capabilities is! List ||
                      capabilities.length >
                          maxAdvertisedApplicationCapabilities) ||
              requestId != null &&
                  (requestId is! String ||
                      requestId.isEmpty ||
                      requestId.length > 128) ||
              response != null &&
                  response != 'accepted' &&
                  response != 'declined' ||
              (request != null && request is! bool)) {
            return;
          }
          payload = invitePayload;
          pairingRequestId = requestId as String?;
          pairingResponse = response as String?;
          if (capabilities is List) {
            featureCapabilities = applicationCapabilitiesFromJson(capabilities);
            featureCapabilityVersion = 1;
          }
          requestPeerCapabilities = request == true;
          if (pathHint != null &&
              version == 1 &&
              response == null &&
              decodedExchange.containsKey('carrierAddresses')) {
            final flag = decodedExchange['privatePathV1'];
            offersPath = flag is int && flag > 0 && flag <= 7 ? flag : 0;
          }
          matrixAddressAdvertised = true;
          peerMatrixAddress = MatrixAddress.fromJson(
            decodedExchange['matrixAddress'],
          )?.encode();
          peerCarrierAddresses =
              MessengerController._carrierAddressesFromExchange(
                decodedExchange['carrierAddresses'],
              );
          peerGroupCarrierAddresses =
              MessengerController._groupCarrierAddressesFromExchange(
                decodedExchange['groupCarrierAddresses'],
              );
          accountStatement = decodedExchange['account'];
          final retired = decodedExchange['retiredPairingRequestIds'];
          if (retired is List && retired.length <= 16) {
            peerRetiredRequestIds = {
              for (final id in retired)
                if (id is String && id.length <= 128) id,
            };
          }
        }
      } on FormatException {
        // Existing peers send the signed invite payload without the wrapper.
      }
    }
    final invite = ContactInvite.tryDecodePayload(payload);
    if (invite == null ||
        invite.deviceId != envelope.senderDeviceId ||
        invite.accountId != envelope.senderAccountId) {
      return;
    }
    if (invite.version >= 6) timing?.enter(ContactStage.verifyInvite);
    if (invite.version >= 6 && !await _crypto.verifyContactInvite(invite)) {
      appendDebugLog(
        'Rejected contact_exchange with an invalid ci6 signature from '
        '${envelope.senderDeviceId}.',
      );
      return;
    }
    timing?.enter(ContactStage.other);
    // A first-contact request from a device id that one of our contacts'
    // accounts lists (with other keys): ignored, never deleting that
    // device. Anyone can sign an invite for any id with their own keys, so
    // the request proves nothing about the listed device.
    if (envelope.protocolVersion == 1 &&
        existing != null &&
        existing.isHiddenDevice &&
        existing.signingPublicKeyBase64 != invite.signingPublicKeyBase64) {
      appendDebugLog(
        'Ignored a contact request from a device id another account lists.',
      );
      return;
    }
    final responseId = pairingRequestId;
    final priorId = existing?.pairingRequestId;
    final follow =
        responseId != null &&
        priorId != null &&
        responseId != priorId &&
        peerRetiredRequestIds.contains(priorId);
    final tagged = responseId != null && responseId == priorId;
    final revived = existing?.revivedAt;
    // Older untagged replies work for the original pairing. Once an
    // explicit request has been replaced, only its own reply can answer it.
    final legacy =
        responseId == null &&
        (priorId == null ||
            (revived == null &&
                existing?.retiredPairingRequestIds.isEmpty == true));
    final plan = exchangePlan(
      response: pairingResponse,
      current: samePairing(),
      authenticated: envelope.protocolVersion != 1,
      known: existing != null,
      pinned: existing != null && _invitePinnedTo(invite, existing),
      blocked: existing?.pendingVerification == true,
      waiting: _waitingForPairing(existing),
      closed:
          existing?.remoteRemovedAt != null ||
          existing?.pairingState == ContactPairingState.declined ||
          existing?.pairingState == ContactPairingState.cancelled,
      matched: tagged || legacy,
      retired:
          responseId != null &&
          (existing?.retiredPairingRequestIds.contains(responseId) ?? false),
      fresh:
          tagged ||
          ((responseId != null || legacy) &&
              (revived == null || envelope.createdAt.isAfter(revived))),
      replaced: existing?.replacedByDeviceId != null,
    );
    if (plan == ContactExchange.ignore) return;
    if (accountStatement != null &&
        envelope.protocolVersion != 1 &&
        pairingResponse != 'declined') {
      timing?.enter(ContactStage.accountDevices);
      if (existing?.ownDevice ?? false) {
        // An unconfirmed device's list waits; the rest of the exchange
        // (routes, carriers) still counts.
        if (!isOwnDeviceUnconfirmed(existing!)) {
          _noteOwnDeviceInTouch(existing);
          await _applyOwnAccountDevices(existing, accountStatement);
        }
      } else {
        await _applyAccountDevices(envelope.senderDeviceId, accountStatement);
      }
      timing?.enter(ContactStage.other);
    }
    if (!samePairing()) return;
    final tombstone = refusal;
    if (tombstone != null &&
        ((pairingRequestId != null &&
                pairingRequestId == tombstone.pairingRequestId) ||
            (pairingRequestId == null &&
                !envelope.createdAt.isAfter(tombstone.removedAt)))) {
      appendDebugLog('Ignored late pairing traffic from a removed contact.');
      // A request repeated after it was declined (or after the contact was
      // removed): the answer may have been lost, so it is given again.
      // Only with the invite the request came with: a repeat bringing other
      // keys or routes is not answered.
      final declined = tombstone.invitePayload == null
          ? null
          : ContactInvite.tryDecodePayload(tombstone.invitePayload!);
      if (envelope.protocolVersion == 1 &&
          pairingRequestId != null &&
          declined != null &&
          declined.publicKeyBase64 == invite.publicKeyBase64 &&
          declined.signingPublicKeyBase64 == invite.signingPublicKeyBase64) {
        _answerPairingAgain(invite.deviceId, () async {
          await _sendPairingResponse(
            PendingContactRequest(
              id: pairingRequestId!,
              senderAccountId: declined.accountId,
              senderDeviceId: declined.deviceId,
              invitePayload: tombstone.invitePayload!,
              receivedAt: _now().toUtc(),
            ),
            'declined',
          );
        });
      }
      return;
    }
    if (plan == ContactExchange.answer && existing != null) {
      // A repeated public request cannot change trust. Only the peer with
      // the pinned keys can read the reply, including when both sides ask.
      timing?.enter(ContactStage.repeatedRequest);
      _answerPairingAgain(
        existing.deviceId,
        () => _sendReciprocalContactExchange(
          existing,
          recipientKnowsIdentity: true,
          pairingRequestId: pairingRequestId,
          pairingResponse: 'accepted',
          pairingStillCurrent: samePairing,
        ),
      );
      return;
    }
    if (existing != null && envelope.protocolVersion != 1) {
      if (plan == ContactExchange.implied) {
        _acceptedByTraffic(existing, sentAt: envelope.createdAt);
        if (!samePairing()) return;
      }
      if (follow && pairingResponse != 'declined') {
        final moved = _contactByDeviceId(
          existing.deviceId,
        )!.copyWith(pairingRequestId: responseId);
        expectedId = responseId;
        _replaceContactRecord(moved);
        if (!samePairing()) return;
        timing?.enter(ContactStage.persistence);
        await _saveSnapshotSilently(notify: false);
        timing?.enter(ContactStage.other);
        if (!samePairing()) return;
      }
      final capabilitySet = featureCapabilities?.toSet();
      var capabilitiesChanged =
          featureCapabilityVersion > 0 &&
          (existing.featureCapabilityVersion != featureCapabilityVersion ||
              capabilitySet == null ||
              existing.featureCapabilities.length != capabilitySet.length ||
              !existing.featureCapabilities.toSet().containsAll(capabilitySet));
      timing?.enter(ContactStage.ratchetCapabilities);
      featureCapabilities = await _withoutStaleRatchetWithdrawal(
        existing,
        featureCapabilities,
        envelope.createdAt,
      );
      timing?.enter(ContactStage.other);
      // The signature was checked above. Read the contact again after the
      // account and ratchet checks, then merge all changes without yielding.
      final current = _contactByDeviceId(invite.deviceId);
      if (current == null || !samePairing()) return;
      var merged = _profileFromVerifiedInvite(
        current,
        invite,
        featureCapabilities: featureCapabilities,
        featureCapabilityVersion: featureCapabilityVersion,
      );
      if (merged == null) return;
      // The time is authenticated but set by the peer: one exchange from a
      // clock running ahead must not freeze later updates.
      final latestAllowed = _now().toUtc().add(const Duration(minutes: 5));
      final sentAt = envelope.createdAt.toUtc();
      final addressAt = sentAt.isAfter(latestAllowed) ? latestAllowed : sentAt;
      SiblingProtocols? sibling;
      if (current.ownDevice &&
          featureCapabilityVersion == 1 &&
          (_contactTrial || _historyIdTrial)) {
        sibling = _siblingProtocols(current, merged, addressAt);
        merged = _withSiblingProtocols(merged, sibling.accepted);
        capabilitiesChanged =
            current.featureCapabilityVersion != featureCapabilityVersion ||
            !setEquals(
              current.featureCapabilities.toSet(),
              merged.featureCapabilities.toSet(),
            );
      }
      // Keep newer timestamps even if the addresses are unchanged. A late
      // withdrawal or advertisement must not roll them back.
      final knownAt = current.matrixAddressAt;
      final changeMatrix =
          matrixAddressAdvertised &&
          (knownAt == null || addressAt.isAfter(knownAt));
      final groupAt = current.groupCarrierAddressesAt;
      final changeGroup =
          peerGroupCarrierAddresses != null &&
          (groupAt == null || addressAt.isAfter(groupAt));
      final carriers = peerCarrierAddresses == null
          ? null
          : mergeCarrierAddresses(
              current.carrierAddresses,
              peerCarrierAddresses,
              at: addressAt,
            );
      if (changeMatrix || changeGroup || carriers != null) {
        merged = merged.copyWith(
          matrixAddress: changeMatrix ? peerMatrixAddress : null,
          clearMatrixAddress: changeMatrix && peerMatrixAddress == null,
          matrixAddressAt: changeMatrix ? addressAt : null,
          groupCarrierAddresses: changeGroup ? peerGroupCarrierAddresses : null,
          groupCarrierAddressesAt: changeGroup ? addressAt : null,
          carrierAddresses: carriers,
        );
      }
      if (!samePairing() ||
          !identical(current, _contactByDeviceId(invite.deviceId))) {
        return;
      }
      if (!identical(merged, current)) {
        bound = merged;
        _replaceContactRecord(merged);
      }
      if (!samePairing()) return;
      if (sibling != null) _retireSiblingProtocols(current.deviceId, sibling);
      final startRepair = _firstContactPull(current, sibling);
      _reachability.ensure(merged.deviceId);
      final status = 'Updated ${merged.alias} profile and route hints.';
      // A regular exchange also carries a bare compatibility copy. Only a
      // successfully written contact list can skip the duplicate save.
      if (!identical(_savedContactRows?.target, _snapshot.contacts)) {
        timing?.enter(ContactStage.persistence);
        beforeContactProfileSaveForTesting?.call();
        if (!samePairing()) return;
        await _persistContactProfile(
          merged.deviceId,
          status,
          bare: !matrixAddressAdvertised,
        );
        timing?.enter(ContactStage.other);
      } else if (_statusMessage != status) {
        _setTransientStatus(status);
      }
      if (!samePairing()) return;
      var updated = _contactByDeviceId(invite.deviceId);
      if (updated?.ownDevice == true && offersPath != null) {
        pathHint?.call(offersPath, addressAt);
      }
      if (updated != null && featureCapabilityVersion >= 1) {
        unawaited(_syncRatchetWithCapabilities(updated));
      }
      if (updated != null &&
          plan == ContactExchange.declined &&
          _waitingForPairing(updated)) {
        updated = updated.copyWith(
          pairingState: ContactPairingState.declined,
          clearPairingLastAttemptAt: true,
        );
        _replaceContactRecord(updated);
        timing?.enter(ContactStage.persistence);
        await _persist(
          '${updated.alias} declined the request. Queued messages and files remain blocked.',
        );
        return;
      }
      if (updated != null &&
          plan == ContactExchange.accepted &&
          _waitingForPairing(updated)) {
        updated = updated.copyWith(
          pairingState: ContactPairingState.accepted,
          clearPairingLastAttemptAt: true,
        );
        _replaceContactRecord(updated);
        if (!samePairing()) return;
        _contactAccepted(updated);
        timing?.enter(ContactStage.persistence);
        await _saveSnapshotSilently(notify: true);
        timing?.enter(ContactStage.other);
        if (!samePairing()) return;
        // If they added us too, they wait for authenticated traffic from
        // us: answer at once.
        if (!(featureCapabilityVersion == 1 &&
            (capabilitiesChanged || requestPeerCapabilities))) {
          unawaited(
            _sendReciprocalContactExchange(
              updated,
              recipientKnowsIdentity: true,
            ).catchError((Object _) => false),
          );
        }
      }
      if (featureCapabilityVersion == 1 &&
          (capabilitiesChanged || requestPeerCapabilities) &&
          updated != null) {
        final replyTo = updated;
        _afterProcessing('Contact exchange reply', () async {
          if (!samePairing()) return;
          await _sendReciprocalContactExchange(
            replyTo,
            recipientKnowsIdentity: true,
          );
          if (startRepair != null && samePairing()) await startRepair();
        });
      }
      final me = identity;
      final capabilityContact = updated;
      if (featureCapabilityVersion == 1 &&
          capabilityContact != null &&
          me != null) {
        timing?.enter(ContactStage.groupRefresh);
        final capabilityDeviceId = capabilityContact.deviceId;
        for (final group in _snapshot.groups.where(
          (group) =>
              group.ownerDeviceId == me.deviceId &&
              group.hasActiveMember(capabilityDeviceId),
        )) {
          if (!samePairing()) return;
          await _sendGroupProfileRefresh(group.groupId);
        }
      }
      return;
    }
    if (plan != ContactExchange.request) return;
    final now = _now().toUtc();
    if (!samePairing()) return;
    final cutoff = now.subtract(_pendingContactRequestTtl);
    final rows = _snapshot.pendingContactRequests;
    if (rows.length > _maxPendingContactRequests) return;
    final previous = rows
        .where(
          (row) =>
              row.senderDeviceId == invite.deviceId &&
              row.receivedAt.isAfter(cutoff),
        )
        .firstOrNull;
    final id = pairingRequestId ?? previous?.id ?? envelope.messageId;
    var facts = 0;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final expired = !row.receivedAt.isAfter(cutoff);
      final sender = row.senderDeviceId == invite.deviceId;
      final sameId = row.id == id;
      facts |=
          ((expired ? 1 : 0) | (sender ? 2 : 0) | (sameId ? 4 : 0)) << (i * 3);
    }
    final keep = pendingRequestMask(rows.length, facts);
    if (keep == null) return;
    if (previous != null && previous.id == id) {
      final prior = ContactInvite.tryDecodePayload(previous.invitePayload);
      if (prior == null ||
          prior.accountId != invite.accountId ||
          prior.publicKeyBase64 != invite.publicKeyBase64 ||
          prior.signingPublicKeyBase64 != invite.signingPublicKeyBase64) {
        return;
      }
      // A late bare compatibility copy cannot strip signed carrier hints,
      // move the expiry or invalidate a review already under way.
      if ((pairingRequestId == null && !previous.untagged) ||
          (previous.invitePayload == payload &&
              previous.untagged == (pairingRequestId == null)) ||
          (pairingRequestId == null &&
              prior.hasSignedCarrierHints &&
              !invite.hasSignedCarrierHints)) {
        return;
      }
    }
    final pending = [
      for (var i = 0; i < rows.length; i++)
        if (keep & (1 << i) != 0) rows[i],
      PendingContactRequest(
        id: id,
        senderAccountId: invite.accountId,
        senderDeviceId: invite.deviceId,
        invitePayload: payload,
        receivedAt: now,
        untagged: pairingRequestId == null,
      ),
    ];
    _snapshot = _snapshot.copyWith(pendingContactRequests: pending);
    timing?.enter(ContactStage.persistence);
    await _persist('New contact request from ${invite.displayName}.');
  }

  /// [carrierInvite] (a ci7 invite sent beside [invitePayload]) when it is
  /// the same identity and its signatures hold; null otherwise.
  Future<String?> _matchingCarrierInvite(
    String invitePayload,
    Object? carrierInvite,
  ) async {
    if (carrierInvite is! String || carrierInvite.length > 8192) return null;
    final base = ContactInvite.tryDecodePayload(invitePayload);
    final extended = ContactInvite.tryDecodePayload(carrierInvite);
    if (base == null ||
        extended == null ||
        !extended.hasSignedCarrierHints ||
        extended.deviceId != base.deviceId ||
        extended.accountId != base.accountId ||
        extended.publicKeyBase64 != base.publicKeyBase64 ||
        extended.signingPublicKeyBase64 != base.signingPublicKeyBase64 ||
        !await _crypto.verifyContactInvite(extended)) {
      return null;
    }
    return carrierInvite;
  }

  /// Runs [answer] unless this device was answered within the last 20 s:
  /// a requester retries every 30 s, and a replayed request must not make
  /// this device send in a loop.
  void _answerPairingAgain(String deviceId, Future<void> Function() answer) {
    final owner = appModeOwner;
    final now = _now();
    if (owner == null || !identical(owner, appModeOwner)) return;
    final last = _pairingAnsweredAt[deviceId];
    if (last != null && now.difference(last) < const Duration(seconds: 20)) {
      return;
    }
    _pairingAnsweredAt.remove(deviceId);
    if (_pairingAnsweredAt.length >= 256) {
      _pairingAnsweredAt.remove(_pairingAnsweredAt.keys.first);
    }
    _pairingAnsweredAt[deviceId] = now;
    unawaited(
      answer().catchError((Object error) {
        if (identical(owner, appModeOwner)) {
          appendDebugLog('Pairing answer not sent: $error');
        }
      }),
    );
  }
}
