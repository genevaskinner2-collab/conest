part of 'messenger_controller.dart';

typedef _FileParent = ({
  int index,
  ConversationRecord chat,
  CanceledParent action,
  int ordinal,
  bool duplicate,
});

bool _sameOfferedFile(AttachmentDescriptor file, AttachmentDescriptor? held) =>
    identical(file, held) ||
    held != null &&
        held.id == file.id &&
        held.sizeBytes == file.sizeBytes &&
        held.fileHashBase64 == file.fileHashBase64 &&
        held.encryptionKeyBase64 == file.encryptionKeyBase64 &&
        held.noncePrefixBase64 == file.noncePrefixBase64 &&
        held.createdAt.isAtSameMomentAs(file.createdAt);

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
    // A quicker route can deliver a caption update before the offer.
    // A newly assigned local ID never inherits the sender's previous edit.
    final received = placement == OfferAction.senderId
        ? _applyEarlyMessageEdit(sender.deviceId, message)
        : message;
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
      message: received,
      descriptor: descriptor,
      posterBytes: poster,
      debugTest: debugTest,
      directReservation: reserved,
    );
    return ownsInbox();
  }

  void _cancelOfferedAttachment(
    ContactRecord sender,
    Map<String, dynamic> payload,
  ) {
    final id = payload['attachmentId'];
    if (id is! String ||
        id.isEmpty ||
        !_outboundReceiptAllowed(id, sender, cancel: true)) {
      return;
    }
    final peer = sender.deviceId;
    _earlyBlobs.discard(peer, id);
    final inbound = _inboundAttachments[id];
    final outbound = _outboundAttachments[id];
    if (inbound == null && outbound == null) {
      if (_settleMissingRelayTransfer(id, peer, DeliveryState.canceled)) {
        unawaited(_saveSnapshotSilently(notify: false));
      }
      return;
    }
    if ((inbound != null && inbound.peerDeviceId != peer) ||
        (outbound != null && outbound.peerDeviceId != peer)) {
      return;
    }

    final owner = appModeOwner;
    final file = inbound?.descriptor ?? outbound!.descriptor;
    final message = inbound?.messageId ?? outbound!.messageId;
    // An own device declining to serve a file never withdraws the original
    // message. Other transfers must still own the exact direct parent.
    final own = inbound?.fromOwnDevice ?? false;
    final action = own
        ? CanceledParent.missing
        : _retireFileParent(peer, message, file, outbound: outbound != null);
    if (owner == null || !identical(owner, appModeOwner)) return;
    if (!identical(inbound, _inboundAttachments[id]) ||
        !identical(outbound, _outboundAttachments[id])) {
      // Ordinary unique-row deletion already owns its cleanup. A listener
      // may also have replaced the transfer while publishing that change.
      if (action == CanceledParent.remove) notifyListeners();
      return;
    }
    _inboundAttachments.remove(id)?.retryTimer?.cancel();
    _outboundAttachments.remove(id);
    _dropLeftBlobs(id, fromDeviceId: peer);
    _removeTransferSession(id);
    final released =
        own ||
        action == CanceledParent.remove ||
        action == CanceledParent.caption ||
        action == CanceledParent.cancelOutbound;
    if (released) {
      _assembledAttachments.remove(id);
      _locallyAvailableAttachments.remove(id);
    }
    unawaited(
      _deleteAttachmentArtifacts(
        id,
        inbound: inbound,
        outbound: outbound,
        // A replacement row can still own the same cache key.
        removed: released ? null : file,
      ),
    );
    if (outbound != null) {
      _outboundRetryTimers.remove(id)?.cancel();
      _clearActiveOutbound(peer, id);
      _outboundQueueByContact[peer]?.remove(id);
      final live = _contactByDeviceId(peer);
      if (live != null) _pumpOutboundQueue(live);
    }
    notifyListeners();
  }

  _FileParent? _findFileParent(
    String peer,
    String message,
    AttachmentDescriptor file, {
    required bool outbound,
    _FileParent? previous,
    bool completeOrdinals = false,
  }) {
    final source = _snapshot.conversations;
    final index = source.indexWhere(
      (c) => c.kind == ConversationKind.direct && c.peerDeviceId == peer,
    );
    if (index < 0) return null;
    final chat = source[index];
    final rows = chat.messages;
    final immutable = _hasImmutableHistory(chat);
    if (immutable &&
        previous?.index == index &&
        identical(previous?.chat, chat)) {
      return previous;
    }
    Iterable<int> candidates() sync* {
      if (immutable &&
          (completeOrdinals || _historyIds.hasCompleteOrdinals(rows))) {
        final index = _historyIds.uniqueOrdinal(rows, message, immutable: true);
        if (index != null) {
          if (index >= 0) yield index;
          return;
        }
      }
      for (var i = 0; i < rows.length; i++) {
        if (rows[i].id == message) yield i;
      }
    }

    final device = identity?.deviceId;
    final resolution = canceledParent(
      candidates(),
      outbound: outbound,
      claim: (slot) {
        final row = rows[slot];
        return canceledParentClaim(
          file: _sameOfferedFile(file, row.attachment),
          author: row.senderDeviceId == (outbound ? device : peer),
          recipient: row.recipientDeviceId == (outbound ? peer : device),
          outbound: row.outbound,
          deleted: row.deleted,
          caption: row.body.isNotEmpty,
          settled:
              row.state == DeliveryState.read ||
              row.state == DeliveryState.delivered,
          canceled: row.state == DeliveryState.canceled,
        );
      },
    );
    return (
      index: index,
      chat: chat,
      action: resolution.action,
      ordinal: resolution.ordinal,
      duplicate: resolution.duplicate,
    );
  }

  CanceledParent _retireFileParent(
    String peer,
    String message,
    AttachmentDescriptor file, {
    required bool outbound,
    _FileParent? previous,
    List<Future<void>>? declining,
    bool markCanceled = false,
  }) {
    final resolution = _findFileParent(
      peer,
      message,
      file,
      outbound: outbound,
      previous: previous,
    );
    if (resolution == null) return CanceledParent.missing;
    final action =
        declining != null && resolution.action == CanceledParent.caption
        ? CanceledParent.remove
        : resolution.action;
    final slot = resolution.ordinal;
    if (slot < 0 || action == CanceledParent.preserve) return action;
    if (!markCanceled &&
        action == CanceledParent.remove &&
        !resolution.duplicate) {
      _deleteMessage(peer, message, retiring: declining);
      return action;
    }
    final source = _snapshot.conversations;
    final chat = resolution.chat;
    final index = resolution.index;
    if (!identical(source[index], chat)) return CanceledParent.missing;
    final rows = chat.messages;
    final immutable = _hasImmutableHistory(chat);
    final original = rows[slot];
    final base = rows is _OwnedChatHistory ? rows._rows : rows;
    if (markCanceled || action == CanceledParent.cancelOutbound) {
      final updated = original.copyWith(state: DeliveryState.canceled);
      final changed = immutable
          ? HistoryChange.replaceOrdinal(base, slot, updated)
          : (List.of(rows)..[slot] = updated);
      _publishReceiptRows(
        index,
        chat,
        changed,
        immutable: immutable,
        replaced: slot,
      );
      if (outbound) _clearOutboundAttempt(peer, message);
    } else {
      // Changing the file changes the preview. Retain ordinals only for a
      // caption, and never apply an ID-wide deletion to mixed legacy rows.
      final List<ChatMessage> changed;
      if (action == CanceledParent.caption) {
        final updated = original.copyWith(clearAttachment: true);
        changed = immutable
            ? HistoryChange.replaceOrdinal(base, slot, updated)
            : (List.of(rows)..[slot] = updated);
      } else {
        changed = HistoryChange.plan(rows.length, slot, remove: true).apply(
          base,
          (row) => identical(row, original),
          indexedFirst: immutable ? slot : null,
          unique: true,
        );
      }
      final next = _OwnedChatHistory(changed);
      if (immutable && action == CanceledParent.caption) {
        _historyIds.receipted(rows, next);
        _historyTimes.receipted(rows, next);
      }
      final chats = List.of(source)..[index] = chat.copyWith(messages: next);
      _digestCache = null;
      _snapshot = _snapshot.copyWith(conversations: chats);
    }
    _markConversationMutationForBatch();
    return action;
  }
}
