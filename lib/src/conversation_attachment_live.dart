part of 'messenger_controller.dart';

/// One copy or dispatch attempt. A route may recheck the same encrypted
/// offer several times. Reuse its exact claim only on an immutable history.
final class _LiveFile {
  _LiveFile.copy(this.controller, this.contact, ChatMessage provisional)
    : owner = controller.appModeOwner,
      descriptor = provisional.attachment!,
      message = provisional.id,
      state = null,
      activated = null;

  _LiveFile.send(this.controller, _OutboundAttachmentState sender)
    : owner = controller.appModeOwner,
      contact = sender.recipient,
      descriptor = sender.descriptor,
      message = sender.messageId,
      state = sender,
      activated = sender.activatedAt;

  final MessengerController controller;
  final Object? owner;
  final ContactRecord contact;
  final AttachmentDescriptor descriptor;
  final String message;
  final _OutboundAttachmentState? state;
  final DateTime? activated;
  String get id => descriptor.id;
  String get peer => contact.deviceId;
  _FileParent? _parent;
  List<TransferSession>? _sessions;
  TransferSession? _session;
  ChatMessage? row;
  ContactRecord? recipient;

  bool get current =>
      owner != null &&
      identical(owner, controller.appModeOwner) &&
      identical(state, controller._outboundAttachments[id]) &&
      identical(activated, state?.activatedAt);

  LiveFileAction decide(LiveFileStep step, {ChatMessage? sealed}) {
    if (!current) return LiveFileAction.stop;
    final sessions = controller._snapshot.transferSessions;
    if (!identical(_sessions, sessions)) {
      _sessions = sessions;
      _session = sessions.where((entry) => entry.id == id).singleOrNull;
    }
    final held = _session;
    final matches =
        held != null &&
        held.direction == TransferDirection.outbound &&
        held.peerDeviceIds.singleOrNull == peer &&
        held.chatDeviceId == null &&
        held.messageId == message &&
        held.state != TransferState.completed &&
        held.state != TransferState.canceled &&
        _sameOfferedFile(descriptor, held.attachment);
    final candidate = recipient = controller._indexedContactByDeviceId(peer);
    final parent = _parent = controller._findFileParent(
      peer,
      message,
      descriptor,
      outbound: true,
      previous: _parent,
    );
    final visible = row = parent != null && parent.ordinal >= 0
        ? parent.chat.messages[parent.ordinal]
        : null;
    return liveFileAction(
      step,
      parent: parent?.action ?? CanceledParent.missing,
      live: current,
      session: matches,
      recipient:
          matches &&
          candidate != null &&
          candidate.canComposeOutbound &&
          contact.sameRecipientAs(candidate) &&
          controller._transferRecipientMatches(held, candidate),
      accepted: candidate?.canSendOutbound == true,
      active: controller._isActiveOutbound(peer, id),
      paused: state?.paused == true,
      duplicate: parent?.duplicate ?? false,
      changed:
          sealed != null &&
          (visible?.body != sealed.body || visible?.albumId != sealed.albumId),
      // Regular edits already publish their own envelope once the message
      // has left pending. Only the earlier pending edit needs a follow-up.
      edited:
          sealed?.state == DeliveryState.pending && visible?.editedAt != null,
      preparing: held?.state == TransferState.preparing,
    );
  }

  Future<void> discard() async {
    final action = decide(LiveFileStep.discard);
    if (action == LiveFileAction.dropRow) {
      controller._deleteMessage(peer, message);
    } else if (action == LiveFileAction.dropJournal) {
      controller._removeTransferSession(id);
    } else {
      return;
    }
    if (identical(owner, controller.appModeOwner)) {
      await controller._saveSnapshotSilently(notify: true, retryOnFlush: true);
    }
  }

  Future<void> release(LiveFileAction action) async {
    final sender = state;
    if (!current ||
        sender == null ||
        (action != LiveFileAction.detach &&
            action != LiveFileAction.release &&
            action != LiveFileAction.retire)) {
      return;
    }
    final session = _session;
    sender.retainedTrial?.cancel();
    controller._outboundRetryTimers.remove(id)?.cancel();
    controller._outboundQueueByContact[peer]?.remove(id);
    controller._outboundAttachments.remove(id);
    controller._clearActiveOutbound(peer, id);
    if (action != LiveFileAction.detach) {
      controller._dropLeftBlobs(id, fromDeviceId: peer);
      if (action == LiveFileAction.retire) {
        controller._retireFileParent(
          peer,
          message,
          descriptor,
          outbound: true,
          previous: _parent,
        );
        controller._setTransferSessionState(
          id,
          TransferState.canceled,
          notify: false,
        );
      } else {
        // The row was replaced. Drop this queue entry without deleting
        // another row's copy or changing the replacement's delivery state.
        controller._removeTransferSession(id);
      }
    }
    final closing = sender.closeFile().catchError((Object error) {
      controller.appendDebugLog(
        'Retiring an attachment failed: ${error.runtimeType}',
      );
    });
    bool sameProfile() => identical(owner, controller.appModeOwner);
    if (sameProfile()) {
      final live = controller._indexedContactByDeviceId(peer);
      if (live != null) controller._pumpOutboundQueue(live);
    }
    await Future.wait([
      closing,
      if (sameProfile() && action != LiveFileAction.detach)
        controller._saveSnapshotSilently(notify: true, retryOnFlush: true),
    ]);
    if (session != null && action == LiveFileAction.retire) {
      await controller._reclaimRetiredSpool(
        session,
        () =>
            sameProfile() &&
            controller._transferSessionById(id)?.state ==
                TransferState.canceled,
      );
    }
  }
}

extension _ConversationLiveFiles on MessengerController {
  void _retryOutgoingFile(_OutboundAttachmentState state) {
    final turn = _LiveFile.send(this, state);
    final action = turn.decide(LiveFileStep.retry);
    if (action != LiveFileAction.queue) {
      unawaited(turn.release(action));
      return;
    }
    state.autoRetries = 0;
    state.servedBlocks.clear();
    state.peerReceivedCount = null;
    state.peerReceivedBytes = null;
    state.peerProgressAt = null;
    _updateMessageState(turn.peer, turn.message, DeliveryState.pending);
    appendDebugLog('User tapped retry for ${turn.id} — re-enqueueing.');
    _enqueueOutbound(turn.recipient!, turn.id);
    _pumpOutboundQueue(turn.recipient!);
    notifyListeners();
  }

  /// Retain the active lane across a caption edit before the first handoff.
  /// A completed handoff gets a normal durable edit instead of another offer.
  Future<void> _dispatchAttachmentOffer(
    ContactRecord contact,
    _OutboundAttachmentState state,
  ) async {
    if (!hasIdentity) {
      _clearActiveOutbound(contact.deviceId, state.descriptor.id);
      _pumpOutboundQueue(contact);
      return;
    }
    final turn = _LiveFile.send(this, state);
    final descriptor = state.descriptor;
    while (turn.current) {
      final next = turn.decide(LiveFileStep.offer);
      if (next != LiveFileAction.send) {
        await turn.release(next);
        return;
      }
      contact = turn.recipient!;
      final message = turn.row!;
      try {
        final me = _requireIdentity();
        final lanHint = _localLanDirectHintPayload(contact);
        final debugTest = _outboundDebugAttachmentTests[descriptor.id];
        final envelope = await _crypto.encryptPayloadEnvelope(
          kind: 'attachment_offer',
          messageId: _randomId('aoff'),
          conversationId: message.conversationId,
          senderAccountId: me.accountId,
          senderDeviceId: me.deviceId,
          recipientDeviceId: contact.deviceId,
          contact: contact,
          plaintext: jsonEncode({
            'descriptor': descriptor.toJson(),
            'parentMessageId': message.id,
            'caption': message.body,
            if (message.albumId != null) 'albumId': message.albumId,
            if (_videoPosters[descriptor.id] != null &&
                _videoPosters[descriptor.id]!.length <= 32 * 1024)
              'posterBase64': base64Encode(_videoPosters[descriptor.id]!),
            if (debugTest != null) 'debugFileTest': debugTest.toJson(),
            ...lanHint,
          }),
          createdAt: message.createdAt,
        );
        void check() {
          if (turn.decide(LiveFileStep.offer, sealed: message) !=
              LiveFileAction.send) {
            throw const TransportSendCancelled('Attachment offer changed.');
          }
        }

        check();
        final route = await _deliverToContact(
          beforeHandoff: check,
          contact: contact,
          recipientDeviceId: contact.deviceId,
          envelope: envelope,
          allowRelayedPaths:
              debugTest?.irohOnly != true || debugTest?.allowIrohRelay == true,
          allowLegacyRoutes: debugTest?.irohOnly != true,
          allowedUnifiedKinds: debugTest?.irohOnly == true
              ? {TransportKind.iroh}
              : null,
        );
        final result = turn.decide(LiveFileStep.accepted, sealed: message);
        if (result != LiveFileAction.confirm &&
            result != LiveFileAction.correct) {
          await turn.release(result);
          return;
        }
        _updateMessageState(
          contact.deviceId,
          message.id,
          route.kind == PeerRouteKind.lan
              ? DeliveryState.local
              : DeliveryState.relayed,
          route: route,
        );
        if (result == LiveFileAction.correct) {
          final revision = turn.row!;
          unawaited(
            _queueBodyRevision(
              turn.recipient!,
              revision,
              turn.owner!,
            ).catchError((Object error) {
              if (identical(turn.owner, appModeOwner)) {
                recordError(
                  'send',
                  'Caption update failed: ${error.runtimeType}',
                );
              }
            }),
          );
        }
        if (state.retainedTrial case final trial?) {
          unawaited(trial._dispatch(state));
        }
        if (relayCopyAnnounced(descriptor.id)) {
          await _repeatRelayAnnouncement(contact, state);
          final repeat = turn.decide(LiveFileStep.offer);
          if (repeat != LiveFileAction.send) {
            await turn.release(repeat);
            return;
          }
          if (relayCopyAnnounced(descriptor.id)) {
            _parkRelayCopy(contact, state);
            return;
          }
        }
        _scheduleBlobLeave(
          contact,
          state,
          viaRelay:
              route.transportKind == TransportKind.conestRelay &&
              route.kind == PeerRouteKind.relay,
        );
        return;
      } catch (error) {
        final failure = turn.decide(LiveFileStep.failed, sealed: message);
        if (failure == LiveFileAction.rebuild) continue;
        if (failure != LiveFileAction.backoff) {
          await turn.release(failure);
          return;
        }
        state.retainedTrial?.cancel();
        _statusMessage = 'Attachment is waiting for a route: $error';
        appendDebugLog(
          'sendAttachment offer failed for ${descriptor.id} '
          '(${descriptor.fileName}): $error',
        );
        _scheduleOutboundReconnect(contact, state, error.toString());
        return;
      }
    }
  }
}
