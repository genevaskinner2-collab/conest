part of 'messenger_controller.dart';

/// Reuse a parent proof only while its exact immutable history survives.
/// A pending contact may have its offer queued, but cannot receive it yet.
final class _OutgoingFile {
  _OutgoingFile(
    this.controller,
    this.session,
    this.original,
    this.current, {
    this.completeOrdinals = false,
  });

  final MessengerController controller;
  final TransferSession session;
  final ContactRecord? original;
  final bool Function() current;
  final bool completeOrdinals;
  _FileParent? parent;
  ContactRecord? peer;
  ChatMessage? linked;
  String get id => session.id;
  String get target => session.peerDeviceIds.first;
  bool get legacyPaused =>
      session.state == TransferState.paused &&
      !session.pausedByMe &&
      !session.pausedByPeer;

  late final _ownsSource =
      session.direction == TransferDirection.outbound &&
      session.peerDeviceIds.length == 1 &&
      session.chatDeviceId == null &&
      session.attachment.id == id &&
      (session.sourceKind == TransferSourceKind.originalPath
          ? session.sourcePath?.isNotEmpty == true
          : session.sourcePath == null &&
                controller._ownsTransferSpool(session));

  SendFileAction decide(SendFileStep step) {
    if (!current()) return SendFileAction.stop;
    final contact = peer = controller._contactByDeviceId(target);
    final recipient = original;
    // The local relationship pins the send. A saved relay notice has its
    // own signing-key checks at recovery, receipt and withdrawal. Rejecting
    // a notice must not discard the user's still-recoverable private copy.
    final bound =
        contact != null &&
        recipient != null &&
        recipient.sameRecipientAs(contact) &&
        controller._transferRecipientMatches(session, contact);
    final match = parent = controller._findFileParent(
      target,
      session.messageId,
      session.attachment,
      outbound: true,
      previous: parent,
      completeOrdinals: completeOrdinals,
    );
    final row = match != null && match.ordinal >= 0
        ? match.chat.messages[match.ordinal]
        : controller._messageById(target, session.messageId);
    linked =
        row != null &&
            row.outbound &&
            row.senderDeviceId != controller.identity?.deviceId
        ? row
        : null;
    return sendFileAction(
      step,
      parent: match?.action ?? CanceledParent.missing,
      live: current(),
      source: _ownsSource,
      recipient: bound,
      duplicate: match?.duplicate ?? false,
      linked: linked != null,
      completed: session.state == TransferState.completed,
      legacy: session.recipientBinding == null,
      paused: session.pausedByMe || session.pausedByPeer || legacyPaused,
      failed: session.state == TransferState.failed,
      relay: session.relayBlobOffer != null,
      send: contact?.canSendOutbound ?? false,
      compose: contact?.canComposeOutbound ?? false,
    );
  }

  void cancelParent() {
    controller._retireFileParent(
      target,
      session.messageId,
      session.attachment,
      outbound: true,
      previous: parent,
    );
  }
}

extension _RestoreOutgoingFile on _TransferRecovery {
  Future<TransferSession?> restoreOutgoing(
    TransferSession original,
    ContactRecord contact,
  ) async {
    final slot = _slots[original.id];
    if (slot == null || slot < 0) return original;
    final scope = _OutgoingFile(
      controller,
      original,
      contact,
      () => _current(original),
      completeOrdinals: (_counts[contact.deviceId] ?? 0) >= 16,
    );
    var session = original;
    final id = session.id;
    final peer = contact.deviceId;
    final root = inventory.root;
    var action = scope.decide(SendFileStep.journal);
    if (action == SendFileAction.pin) {
      // Pin the first verified relationship of a legacy queue entry. The
      // original journal still owns disk checks until the replacement saves.
      session = session.copyWith(
        recipientBinding: controller._transferRecipientBinding(scope.peer!),
      );
    }

    String? source;
    var promoted = false;
    if (action == SendFileAction.pin || action == SendFileAction.inspect) {
      source = session.sourceKind == TransferSourceKind.originalPath
          ? session.sourcePath
          : p.join(root.path, session.relativePath);
      var stat = await File(source!).stat();
      if (!scope.current()) return null;
      if (stat.type == FileSystemEntityType.notFound &&
          session.sourceKind == TransferSourceKind.privateSpool &&
          controller._locallyAvailableAttachments.remove(id)) {
        source = await controller._verifiedPromotedSpool(
          root,
          original,
          contact,
        );
        if (!scope.current()) return null;
        if (source != null) {
          promoted = true;
          stat = await File(source).stat();
        }
      }
      final step = stat.type != FileSystemEntityType.file
          ? SendFileStep.missing
          : stat.size != session.attachment.sizeBytes ||
                (session.sourceKind == TransferSourceKind.originalPath &&
                    session.sourceModifiedAt != null &&
                    stat.modified != session.sourceModifiedAt)
          ? SendFileStep.changed
          : promoted
          ? SendFileStep.promoted
          : SendFileStep.present;
      action = scope.decide(step);
    }
    if (action == SendFileAction.stop) return null;
    if (action == SendFileAction.keep) return session;
    if (action == SendFileAction.retire) {
      scope.cancelParent();
      if (!scope.current()) return null;
      await controller._reclaimRetiredSpool(
        session,
        scope.current,
        directory: root,
      );
      return scope.current()
          ? session.copyWith(state: TransferState.canceled)
          : null;
    }
    final error = switch (action) {
      SendFileAction.linked => 'This transfer belongs to another device.',
      SendFileAction.hold =>
        'The original message or file changed. Select and resend the file.',
      SendFileAction.recoverRelay =>
        'Prepared file missing. Tap Retry to restore the relay copy.',
      SendFileAction.missing =>
        'Prepared attachment data is unavailable. Select and resend the file.',
      SendFileAction.changed =>
        'The attachment source changed. Select and resend the file.',
      _ => null,
    };
    if (error != null) {
      // Only a unique, bound row can reflect a source failure. A restored
      // session can share a message ID with someone else's later message.
      final linked = scope.linked;
      final foreign = action == SendFileAction.linked;
      if (action == SendFileAction.hold || foreign) {
        controller._locallyAvailableAttachments.remove(id);
      }
      if (action != SendFileAction.hold &&
          (!foreign ||
              (linked != null &&
                  !linked.deleted &&
                  linked.state.awaitsRecipientAck &&
                  linked.recipientDeviceId == peer &&
                  scope.parent?.duplicate == false &&
                  _sameOfferedFile(session.attachment, linked.attachment)))) {
        controller._updateMessageState(
          peer,
          session.messageId,
          DeliveryState.failed,
        );
      }
      if (!scope.current()) return null;
      if (session.state == TransferState.failed && session.lastError == error) {
        return session;
      }
      controller.appendDebugLog('Could not restore outbound $id: $error');
      return session.copyWith(
        state: TransferState.failed,
        updatedAt: controller._now().toUtc(),
        lastError: error,
      );
    }

    final sender =
        _OutboundAttachmentState(
            recipient: scope.peer!,
            messageId: session.messageId,
            sourcePath: source!,
            promoted: promoted,
            sourceKind: session.sourceKind,
            descriptor: session.attachment,
            requiresLan: session.requiresLan,
            lanOnly: session.lanOnly,
          )
          ..pausedByMe = session.pausedByMe || scope.legacyPaused
          ..pausedByPeer = session.pausedByPeer;
    controller._outboundAttachments[id] = sender;
    controller._locallyAvailableAttachments.add(id);
    if (action == SendFileAction.queue || action == SendFileAction.reconnect) {
      controller._enqueueOutbound(scope.peer!, id);
    }
    if (action == SendFileAction.reconnect ||
        action == SendFileAction.restorePause) {
      return session.copyWith(
        state: sender.paused
            ? TransferState.paused
            : TransferState.reconnecting,
        clearLastError: true,
      );
    }
    return session;
  }
}

extension _CancelOutgoingFile on MessengerController {
  Future<void> _cancelOutgoingFile(String id, {bool preparing = false}) async {
    final owner = appModeOwner;
    final session = _transferSessionById(id);
    if (owner == null ||
        session == null ||
        session.direction != TransferDirection.outbound ||
        session.peerDeviceIds.length != 1) {
      return;
    }
    final state = _outboundAttachments[id];
    final target = session.peerDeviceIds.single;
    final missing = !preparing && state == null
        ? _missingRelayTransfer(id)
        : null;
    if (!preparing && state == null && missing == null) return;
    if (state != null &&
        (state.peerDeviceId != target ||
            state.messageId != session.messageId ||
            !_sameOfferedFile(state.descriptor, session.attachment))) {
      return;
    }
    bool current() =>
        identical(owner, appModeOwner) &&
        identical(state, _outboundAttachments[id]) &&
        identical(session, _transferSessionById(id));
    final scope = _OutgoingFile(
      this,
      session,
      state?.recipient ?? _contactByDeviceId(target),
      current,
    );
    final action = scope.decide(
      preparing ? SendFileStep.cancelPreparation : SendFileStep.cancel,
    );
    if (action == SendFileAction.stop) return;
    final recipient = scope.peer;
    if (missing != null) {
      if (action == SendFileAction.cancelLocal) return;
      _settleMissingRelayTransfer(id, target, DeliveryState.canceled);
      if (action == SendFileAction.cancelPeer &&
          recipient != null &&
          missing.relayBlobOffer?['peerSigningKey'] ==
              recipient.signingPublicKeyBase64) {
        unawaited(_sendAttachmentCancel(recipient, id));
      }
      if (identical(owner, appModeOwner)) {
        await _saveSnapshotSilently(notify: false, retryOnFlush: true);
      }
      return;
    }
    if (preparing) _canceledTransferPreparations.add(id);
    final local = action == SendFileAction.cancelLocal;
    if (!local) scope.cancelParent();
    if (!current()) return;
    _dropLeftBlobs(id, fromDeviceId: target);
    _outboundRetryTimers.remove(id)?.cancel();
    _outboundAttachments.remove(id);
    _clearActiveOutbound(target, id);
    _outboundQueueByContact[target]?.remove(id);
    _setTransferSessionState(id, TransferState.canceled);
    if (action == SendFileAction.cancelPeer &&
        recipient != null &&
        identical(owner, appModeOwner)) {
      unawaited(_sendAttachmentCancel(recipient, id));
    }
    final retiring = state == null
        ? null
        : local
        ? state.closeFile()
        : _deleteAttachmentArtifacts(id, outbound: state);
    if (recipient != null && identical(owner, appModeOwner)) {
      _pumpOutboundQueue(recipient);
      notifyListeners();
    }
    await Future.wait([
      if (retiring != null) retiring,
      if (identical(owner, appModeOwner))
        _saveSnapshotSilently(notify: preparing, retryOnFlush: true),
    ]);
  }
}
