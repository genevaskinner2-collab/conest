part of 'messenger_controller.dart';

extension _ConversationCompose on MessengerController {
  bool _composeOwner(Object? owner, IdentityRecord sender) {
    final live = identity;
    return owner != null &&
        !_historyInactive &&
        identical(owner, appModeOwner) &&
        live != null &&
        live.deviceId == sender.deviceId &&
        live.accountId == sender.accountId &&
        live.publicKeyBase64 == sender.publicKeyBase64 &&
        live.signingPublicKeyBase64 == sender.signingPublicKeyBase64 &&
        live.accountKeyPublicBase64 == sender.accountKeyPublicBase64;
  }

  ContactRecord? _composePeer(ContactRecord target) {
    final live = _indexedContactByDeviceId(target.deviceId);
    if (live == null ||
        live.accountAnchorDeviceId != target.accountAnchorDeviceId ||
        !target.sameRecipientAs(live)) {
      return null;
    }
    return live;
  }

  Future<void> _composeMessage(
    ContactRecord contact,
    String body, {
    ChatMessage? replyTo,
    String? outgoingMessageId,
    LinkPreview? linkPreview,
  }) async {
    final me = _requireIdentity();
    final trimmed = body.trim();
    if (trimmed.isEmpty) return;
    final owner = appModeOwner;
    final inbox = _directInboxOwner;
    final id = contact.deviceId;
    final saved = id == me.deviceId;
    if (!saved && !contact.canComposeOutbound) {
      throw StateError('Cannot compose to ${contact.alias} while blocked.');
    }
    // Rendering a thumbnail can outlive a contact or the entire vault.
    // Saved keeps its original, local-only preview behavior.
    final attached = saved || linkPreview == null
        ? null
        : await _previewToSend(linkPreview, trimmed);
    final now = _now().toUtc();
    final live = saved ? null : _composePeer(contact);
    final action = composeAction(
      ComposeStep.stage,
      owner: _composeOwner(owner, me),
      matching: saved
          ? contact.accountId == me.accountId &&
                contact.publicKeyBase64 == me.publicKeyBase64
          : live != null,
      saved: saved,
      eligible: live?.canComposeOutbound == true,
      accepted: live?.canSendOutbound == true,
      explicit: outgoingMessageId != null,
    );
    if (action == ComposeAction.reject) {
      throw StateError('The message destination changed.');
    }
    final message = ChatMessage(
      id: outgoingMessageId ?? _randomId('msg'),
      conversationId: _crypto.conversationIdFor(id),
      senderDeviceId: me.deviceId,
      recipientDeviceId: id,
      body: trimmed,
      outbound: true,
      state: action == ComposeAction.save
          ? DeliveryState.delivered
          : DeliveryState.pending,
      createdAt: now,
      replyToMessageId: replyTo?.id,
      replySnippet: replyTo == null ? null : _replySnippetForMessage(replyTo),
      replySenderDeviceId: replyTo?.senderDeviceId,
      replySenderDisplayName: replyTo == null
          ? null
          : _replySenderDisplayName(replyTo),
      linkPreview: attached,
    );
    if (!_upsertMessage(id, message, inboxOwner: inbox)) {
      throw StateError('The message destination changed.');
    }
    _cold.retryRound = 0;
    _cold.rearm();
    _syncSentMessage(id, message, savedText: saved);
    if (action == ComposeAction.save) {
      await _persist('Saved.');
      return;
    }
    _markRuntimeActivity();
    if (action == ComposeAction.hold) {
      await _persist(
        'Message saved locally. It will send after ${live!.alias} accepts the contact request.',
      );
      return;
    }
    await _persist('Trying LAN first, then relay for ${live!.alias}.');

    // A canceled send, a newer revision or another transport's receipt
    // owns its row now. Never downgrade it when this attempt returns.
    ContactRecord? current(ComposeStep step) {
      if (!_composeOwner(owner, me)) return null;
      final peer = _composePeer(live);
      final row = _messageById(id, message.id);
      final disposition = composeAction(
        step,
        owner: _composeOwner(owner, me) && conestActive,
        matching: peer != null,
        saved: false,
        eligible: peer?.canComposeOutbound == true,
        accepted: peer?.canSendOutbound == true,
        current: identical(row, message),
        pending: row?.state == DeliveryState.pending,
        file: row?.attachment != null,
      );
      return disposition == ComposeAction.ignore ? null : peer;
    }

    final peer = current(ComposeStep.dispatch);
    if (peer == null) return;
    final delivered = await _tryDeliverExistingMessage(
      contact: peer,
      message: message,
    );
    if (!delivered && current(ComposeStep.failed) != null) {
      _lastRelayStatus = 'queued for retry';
      await _persist(
        'Message queued. The app will retry direct routes and relays while polling.',
      );
    }
  }

  Future<void> _cancelPendingMessage(
    ContactRecord contact,
    String messageId,
  ) async {
    final owner = appModeOwner;
    final me = _requireIdentity();
    final id = contact.deviceId;
    final row = _messageById(id, messageId);
    final live = _composePeer(contact);
    final attachment = row?.attachment?.id;
    final action = composeAction(
      ComposeStep.cancel,
      owner: _composeOwner(owner, me),
      matching: live != null,
      saved: id == me.deviceId,
      eligible: live?.canComposeOutbound == true,
      accepted: live?.canSendOutbound == true,
      current:
          row != null &&
          row.outbound &&
          row.senderDeviceId == me.deviceId &&
          row.recipientDeviceId == id,
      pending: row?.state == DeliveryState.pending,
      file: attachment != null,
    );
    if (action == ComposeAction.reject || live == null) {
      throw ArgumentError('Message not found.');
    }
    if (action == ComposeAction.notPending) {
      throw ArgumentError('Only pending messages can be canceled.');
    }
    _deleteMessage(id, messageId);
    if (!_composeOwner(owner, me)) return;
    if (action == ComposeAction.cancelFile &&
        attachment != null &&
        _composePeer(live)?.canSendOutbound == true) {
      unawaited(_sendAttachmentCancel(live, attachment));
    }
    await _persist('Canceled and deleted pending message to ${live.alias}.');
  }
}
