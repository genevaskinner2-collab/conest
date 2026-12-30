part of 'messenger_controller.dart';

extension _ConversationAttachmentOffer on MessengerController {
  /// Only the receiver that reserved this exact pending file can prepare
  /// its storage. A matching completed copy can answer an offer again.
  OfferAction _projectIncomingOffer(
    ContactRecord sender,
    AttachmentDescriptor descriptor, {
    required bool current,
    String? reservation,
  }) {
    final active =
        _inboundAttachments.containsKey(descriptor.id) ||
        _outboundAttachments.containsKey(descriptor.id);
    final held = !current || active
        ? null
        : reservation == null
        ? messageForAttachment(descriptor.id)
        : _messageById(sender.deviceId, reservation);
    final existing = held?.attachment;
    final sameSender = held?.senderDeviceId == sender.deviceId;
    final recipient = held?.recipientDeviceId == identity?.deviceId;
    final same =
        identical(existing, descriptor) ||
        reservation == null &&
            existing != null &&
            sameSender &&
            recipient &&
            jsonEncode(existing.toJson()) == jsonEncode(descriptor.toJson());
    return projectOffer(
      current: current,
      active: active,
      held: held != null,
      outbound: held?.outbound ?? false,
      deleted: held?.deleted ?? false,
      canceled: held?.state == DeliveryState.canceled,
      recipient: recipient,
      sender: sameSender,
      exact: same,
      local:
          reservation == null &&
          same &&
          attachmentAvailableLocally(descriptor.id),
      delivered:
          held?.state == DeliveryState.delivered ||
          held?.state == DeliveryState.read,
      reserved: reservation != null,
    );
  }

  /// A false result leaves a retired or interrupted publication for retry.
  Future<bool> _handleAttachmentOffer(
    ContactRecord sender,
    RelayEnvelope envelope,
    Map<String, dynamic> payload,
    PeerRouteKind ingress,
  ) async {
    final inbox = _directInboxOwner;
    final owner = _earlyBlobs;
    bool ownsInbox() =>
        identical(owner, _earlyBlobs) && _directInboxCurrent(inbox, envelope);
    bool current() {
      if (!ownsInbox()) return false;
      final live = _indexedContactByDeviceId(sender.deviceId);
      if (live == null || !sender.sameRecipientAs(live)) return false;
      return sender.ownDevice
          ? live.canSendOutbound && !_droppedByIngressMode(live, ingress)
          : _directSenderCurrent(sender, ingress);
    }

    if (!current()) return ownsInbox();
    // The first chunk request can already use the sender's direct route.
    _cachePeerLanDirectFromPayload(sender.deviceId, payload);
    final descriptorJson = payload['descriptor'];
    if (descriptorJson is! Map<String, dynamic>) {
      return true;
    }
    final AttachmentDescriptor descriptor;
    try {
      descriptor = _validateIncomingAttachmentDescriptor(
        AttachmentDescriptor.fromJson(descriptorJson),
        offerSender: sender,
      );
    } catch (_) {
      if (!current()) return ownsInbox();
      _setTransientStatus(
        'Rejected malformed attachment offer from ${sender.alias}.',
      );
      return true;
    }
    if (!current()) return ownsInbox();
    final rawDebugTest = payload['debugFileTest'];
    final debugTest = DebugAttachmentTestSpec.tryParse(rawDebugTest);
    final debugAuthorization = debugTest == null
        ? null
        : _authorizedInboundDebugFileTests.remove(debugTest.testId);
    final debugAuthorized =
        debugAuthorization != null &&
        debugAuthorization.peerDeviceId == sender.deviceId &&
        debugAuthorization.expiresAt.isAfter(_now().toUtc());
    if (rawDebugTest != null &&
        (debugTest == null ||
            _debugBuildId == null ||
            debugTest.buildId != _debugBuildId ||
            !debugAuthorized ||
            debugAuthorization.irohOnly != debugTest.irohOnly ||
            debugAuthorization.allowIrohRelay != debugTest.allowIrohRelay ||
            descriptor.mimeType != 'application/x-conest-transfer-test' ||
            descriptor.sizeBytes != debugTest.sizeMiB * 1024 * 1024)) {
      appendDebugLog(
        'Rejected automatic file-test offer from ${sender.alias}: '
        'debug build/protocol mismatch.',
      );
      return true;
    }

    final action = _projectIncomingOffer(
      sender,
      descriptor,
      current: current(),
    );
    if (action == OfferAction.confirm) {
      _answerOfferForCompletedAttachment(sender, descriptor.id);
      return true;
    }
    if (action == OfferAction.duplicate) {
      appendDebugLog(
        'Dropping duplicate attachment_offer for ${descriptor.id} '
        'from ${sender.alias}.',
      );
      return true;
    }
    if (action != OfferAction.inspect) return ownsInbox();
    final caption = payload['caption'] ?? '';
    final album = payload['albumId'];
    final parent = payload['parentMessageId'];
    if (caption is! String ||
        album != null && album is! String ||
        parent != null && parent is! String) {
      _setTransientStatus('Rejected invalid attachment metadata.');
      return true;
    }
    final manifest = descriptor.thumbnailBase64;
    final rawPoster = manifest ?? payload['posterBase64'];
    Uint8List? poster;
    if (rawPoster != null) {
      if (rawPoster is! String ||
          manifest == null && rawPoster.isEmpty ||
          inboundBase64Bytes(rawPoster, 32 * 1024) < 0) {
        return true;
      }
      try {
        poster = base64Decode(rawPoster);
      } on FormatException {
        return true;
      }
    }
    final me = _requireIdentity();
    // Read the injectable clock before choosing an ID. A local message may
    // have claimed the sender's ID or the peer may have been removed.
    final createdAt = _localTimeOf(sender.deviceId, envelope.createdAt);
    if (!current()) return ownsInbox();
    final albumId = album as String?;
    final parentId = parent as String?;
    final probe =
        parentId != null && parentId.isNotEmpty && parentId.length <= 160;
    final placement = placeOffer(
      caption: caption.length,
      album: albumId == null
          ? -1
          : albumId.length <= 160 &&
                RegExp(r'[\x00-\x1f\x7f]').hasMatch(albumId)
          ? -2
          : albumId.length,
      parent: parentId?.length ?? -1,
      poster: poster?.length ?? -1,
      deleted:
          probe &&
          (_locallyDeletedMessageIds.contains(parentId) ||
              _directDeleted(_chatIdFor(sender), sender.deviceId, parentId)),
      occupied: probe && _messageById(sender.deviceId, parentId) != null,
    );
    if (placement == OfferAction.invalid) {
      _setTransientStatus('Rejected invalid attachment metadata.');
      return true;
    }
    if (placement == OfferAction.retire || !current()) return ownsInbox();
    final message = ChatMessage(
      id: placement == OfferAction.senderId ? parentId! : _randomId('msg'),
      conversationId: _crypto.conversationIdFor(sender.deviceId),
      senderDeviceId: sender.deviceId,
      recipientDeviceId: me.deviceId,
      body: caption,
      outbound: false,
      state: DeliveryState.pending,
      createdAt: createdAt,
      senderDisplayName: sender.alias,
      attachment: descriptor,
      albumId: albumId,
      route: _ingressRoute,
    );
    if (!_upsertMessage(sender.deviceId, message, inboxOwner: inbox)) {
      return false;
    }
    bool reserved() =>
        _projectIncomingOffer(
          sender,
          descriptor,
          current: current(),
          reservation: message.id,
        ) ==
        OfferAction.prepare;
    if (!reserved()) return ownsInbox();
    await _startInboundAttachment(
      sender: sender,
      chatId: sender.deviceId,
      message: message,
      descriptor: descriptor,
      posterBytes: poster,
      debugTest: debugTest,
      directReservation: reserved,
    );
    return ownsInbox();
  }
}
