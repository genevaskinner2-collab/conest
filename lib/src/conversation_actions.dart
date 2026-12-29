part of 'messenger_controller.dart';

extension _ConversationActions on MessengerController {
  PlainMatrixAction _matrixAction(
    PlainMatrixStage stage,
    ChatMessage row, {
    required bool owned,
    required bool linked,
    required bool unchanged,
  }) => plainMatrixAction(
    stage,
    _receiptState(row.state),
    owned: owned,
    linked: linked,
    text:
        row.outbound &&
        !row.deleted &&
        row.attachment == null &&
        row.body.trim().isNotEmpty,
    busy: _plainMatrixInFlight.contains(row.id),
    plain: row.route == MessageRoute.plainMatrix,
    unchanged: unchanged,
  );

  bool _canSendPlainMatrix(String id, ChatMessage message) =>
      _matrixAction(
        PlainMatrixStage.offer,
        message,
        owned: !_disposed && _contactByDeviceId(id)?.canSendOutbound == true,
        linked:
            _matrixClient?.sessionIncarnation != null &&
            conestActive &&
            matrixUserIdFor(id) != null,
        unchanged: true,
      ) ==
      PlainMatrixAction.claim;

  Future<void> _sendPlainMatrix(ContactRecord contact, String messageId) async {
    final owner = _directInboxOwner;
    final id = contact.deviceId;
    final client = _matrixClient;
    final session = client?.sessionIncarnation;
    final message = _messageById(id, messageId);
    final peer = _contactByDeviceId(id);
    final userId = matrixUserIdFor(id);
    if (client == null ||
        session == null ||
        peer == null ||
        userId == null ||
        !contact.sameRecipientAs(peer) ||
        message == null ||
        !_canSendPlainMatrix(id, message)) {
      throw StateError('This message cannot be sent through Matrix.');
    }

    bool active() => !_disposed && identical(owner, _directInboxOwner);
    ChatMessage? claimed() {
      if (!active()) return null;
      final live = _contactByDeviceId(id);
      if (live == null || !peer.sameRecipientAs(live)) return null;
      final row = _messageById(id, messageId);
      return row != null &&
              row.senderDeviceId == message.senderDeviceId &&
              row.recipientDeviceId == message.recipientDeviceId &&
              row.createdAt == message.createdAt
          ? row
          : null;
    }

    PlainMatrixAction decide(PlainMatrixStage stage, ChatMessage row) =>
        _matrixAction(
          stage,
          row,
          owned: active(),
          linked:
              conestActive &&
              identical(_matrixClient, client) &&
              identical(session, client.sessionIncarnation) &&
              _contactByDeviceId(id)?.canSendOutbound == true &&
              matrixUserIdFor(id) == userId,
          unchanged:
              row.body == message.body && row.editedAt == message.editedAt,
        );

    void checkHandoff() {
      final row = claimed();
      if (row == null ||
          decide(PlainMatrixStage.handoff, row) != PlainMatrixAction.dispatch) {
        throw StateError('The message or the Matrix account changed.');
      }
    }

    _plainMatrixInFlight.add(messageId);
    try {
      try {
        // Retire Conest retries before either call can leave this device.
        _clearOutboundAttempt(id, messageId);
        _upsertMessage(id, message.copyWith(route: MessageRoute.plainMatrix));
        notifyListeners();
        checkHandoff();
        final handoff = await client.prepareDirectHandoff(userId);
        checkHandoff();
        await handoff.send(message.body);
      } catch (_) {
        final row = claimed();
        if (row != null &&
            decide(PlainMatrixStage.failed, row) == PlainMatrixAction.release) {
          _upsertMessage(id, row.copyWith(clearRoute: true));
          notifyListeners();
        }
        rethrow;
      }
      if (!active()) return;
      final row = claimed();
      if (row == null) return;
      final action = decide(PlainMatrixStage.complete, row);
      if (action != PlainMatrixAction.relayed &&
          action != PlainMatrixAction.retain) {
        return;
      }
      _upsertMessage(
        id,
        row.copyWith(
          state: action == PlainMatrixAction.relayed
              ? DeliveryState.relayed
              : null,
          route: MessageRoute.plainMatrix,
          transportKind: TransportKind.matrix,
          transportPath: TransportPathKind.relayed,
          transportDetail: 'Matrix direct chat with $userId',
        ),
      );
      if (active()) {
        await _persist('Sent to ${contact.alias} as a plain Matrix message.');
      }
    } finally {
      if (active()) _plainMatrixInFlight.remove(messageId);
    }
  }

  Future<void> _deleteAlbum(String albumId) async {
    if (_disposed || albumId.isEmpty) return;
    final generation = _directInboxOwner;
    bool active() => !_disposed && identical(generation, _directInboxOwner);
    final targets =
        <
          ({
            String peerDeviceId,
            String messageId,
            ChatMessage row,
            ConversationKind kind,
          })
        >[];
    for (final conversation in _snapshot.conversations) {
      for (final message in conversation.messages) {
        if (message.albumId == albumId) {
          targets.add((
            peerDeviceId: conversation.peerDeviceId,
            messageId: message.id,
            row: message,
            kind: conversation.kind,
          ));
        }
      }
    }
    if (targets.isEmpty) return;
    final owner = identity;
    if (owner != null &&
        targets.any(
          (t) =>
              t.kind == ConversationKind.direct &&
              t.peerDeviceId == owner.deviceId,
        )) {
      _vaultStore.stageSavedDeletion(
        owner,
        targets
            .where(
              (t) =>
                  t.kind == ConversationKind.direct &&
                  t.peerDeviceId == owner.deviceId,
            )
            .map((t) => t.messageId),
        validateOnly: true,
      );
    }
    for (final target in targets) {
      if (!active()) return;
      bool stillTarget() {
        final chat = _snapshot.conversations
            .where(
              (c) =>
                  c.kind == target.kind &&
                  c.peerDeviceId == target.peerDeviceId,
            )
            .firstOrNull;
        if (chat == null) return false;
        final index = _historyIds.indexOf(
          chat.messages,
          target.messageId,
          immutable: _hasImmutableHistory(chat),
        );
        if (index < 0) return false;
        final row = chat.messages[index];
        return row.albumId == albumId &&
            row.createdAt == target.row.createdAt &&
            row.senderDeviceId == target.row.senderDeviceId &&
            row.attachment?.id == target.row.attachment?.id;
      }

      if (!stillTarget()) continue;
      if (target.kind != ConversationKind.direct) {
        _deleteMessage(
          target.peerDeviceId,
          target.messageId,
          kind: target.kind,
        );
        continue;
      }
      if (owner != null && target.peerDeviceId == owner.deviceId) {
        if (!identical(owner, identity)) return;
        await deleteMessage(
          contact: savedMessagesContact!,
          messageId: target.messageId,
        );
        continue;
      }
      final contact = _contactByDeviceId(target.peerDeviceId);
      try {
        if (contact != null) {
          await deleteMessage(contact: contact, messageId: target.messageId);
        } else {
          _deleteMessage(target.peerDeviceId, target.messageId);
        }
      } catch (_) {
        if (active() && stillTarget()) {
          _deleteMessage(target.peerDeviceId, target.messageId);
        }
      }
    }
  }

  /// Cancels every in-flight outbound transfer in [albumId]. Each member
  /// uses the existing per-attachment cancel path so the receiver still
  /// gets `attachment_cancel` envelopes.
  Future<void> _cancelAlbum(String albumId) async {
    if (_disposed || albumId.isEmpty) return;
    final generation = _directInboxOwner;
    bool active() => !_disposed && identical(generation, _directInboxOwner);
    final outboundMembers = <({ContactRecord contact, ChatMessage message})>[];
    for (final conversation in _snapshot.conversations) {
      for (final message in conversation.messages) {
        if (message.albumId != albumId || !message.outbound) continue;
        final contact = _contactByDeviceId(conversation.peerDeviceId);
        if (contact == null) continue;
        outboundMembers.add((contact: contact, message: message));
      }
    }
    for (final entry in outboundMembers) {
      if (!active()) return;
      final attachmentId = entry.message.attachment?.id;
      final current = _messageById(entry.contact.deviceId, entry.message.id);
      final peer = _contactByDeviceId(entry.contact.deviceId);
      if (attachmentId == null ||
          current == null ||
          peer == null ||
          !entry.contact.sameRecipientAs(peer) ||
          current.albumId != albumId ||
          current.attachment?.id != attachmentId ||
          !current.outbound ||
          current.createdAt != entry.message.createdAt ||
          !current.state.awaitsRecipientAck) {
        continue;
      }
      try {
        if (current.state == DeliveryState.pending) {
          await cancelPendingMessage(
            contact: entry.contact,
            messageId: entry.message.id,
          );
        } else {
          unawaited(_sendAttachmentCancel(entry.contact, attachmentId));
          _dropLeftBlobs(attachmentId);
          _clearOutboundAttempt(entry.contact.deviceId, entry.message.id);
          _outboundRetryTimers.remove(attachmentId)?.cancel();
          _closeRemovedOutbound(attachmentId);
          _clearActiveOutbound(entry.contact.deviceId, attachmentId);
          _outboundQueueByContact[entry.contact.deviceId]?.remove(attachmentId);
          _updateMessageState(
            entry.contact.deviceId,
            entry.message.id,
            DeliveryState.canceled,
          );
          _pumpOutboundQueue(entry.contact);
        }
      } catch (_) {
        // Best-effort; per-member failure should not block the rest.
      }
    }
    if (active()) notifyListeners();
  }

  Future<void> _deleteForContact({
    required ContactRecord contact,
    required String messageId,
  }) async {
    if (_disposed) return;
    final generation = _directInboxOwner;
    final profile = _contactApprovalOwner;
    final owner = identity;
    final message = _messageById(contact.deviceId, messageId);
    if (message == null) {
      throw ArgumentError('Message not found.');
    }
    if (owner != null && contact.deviceId == owner.deviceId) {
      _vaultStore.stageSavedDeletion(owner, [messageId]);
    }
    final attachmentId = message.attachment?.id;
    // _deleteMessage retires both transfer directions before cleanup.
    _clearOutboundAttempt(contact.deviceId, messageId);
    if (profile != null &&
        identical(profile, _contactApprovalOwner) &&
        owner != null &&
        identical(owner, identity)) {
      _withdrawDeletedCopy(owner, contact.deviceId, message, incoming: false);
    }
    _deleteMessage(contact.deviceId, messageId);
    bool active() => !_disposed && identical(generation, _directInboxOwner);
    if (!active()) return;
    await _persist('Message deleted locally.');
    if (!active() || contact.deviceId == owner?.deviceId) return;
    final live = _contactByDeviceId(contact.deviceId);
    if (live == null ||
        !contact.sameRecipientAs(live) ||
        _messageById(contact.deviceId, messageId) != null) {
      return;
    }

    // nightly.12: send attachment_cancel whenever the deleted message
    // carries an attachment, regardless of direction. Pre-nightly.12
    // this only fired for OUTBOUND messages, so receiver-side deletes
    // of an in-flight transfer never told the sender to stop pushing
    // chunks. Now both directions notify the peer; the outbox makes the
    // notification at-least-once.
    if (attachmentId != null) {
      unawaited(_sendAttachmentCancel(live, attachmentId));
    }
    if (!message.outbound || message.state == DeliveryState.pending) {
      return;
    }
    final sent = await _sendMessageDeletion(
      contact: live,
      targetMessageId: messageId,
    );
    if (!active()) return;
    await _persist(
      sent
          ? 'Message deleted here and deletion was sent to ${contact.alias}.'
          : 'Message deleted here. Remote deletion could not be sent yet.',
    );
  }
}
