part of 'messenger_controller.dart';

/// One user action. A contact refresh may replace its record, but a new
/// pairing, account, inbox or transfer cannot inherit this permission.
class _ManualFile {
  _ManualFile(this.controller, this.state)
    : profile = controller.appModeOwner,
      inbox = controller._directInboxOwner,
      turn = controller._acceptingIncomingAttachmentIds,
      sender = controller._contactByDeviceId(state.peerDeviceId),
      owner = state.fromOwnDevice
          ? controller._historyOwner(
              state.peerDeviceId,
              account: controller.identity?.accountId,
            )
          : null;

  final MessengerController controller;
  final _InboundAttachmentState state;
  final Object? profile;
  final Object inbox;
  final Set<String> turn;
  final ContactRecord? sender;
  final _HistoryOwner? owner;
  _FileParent? parent;

  String get id => state.descriptor.id;
  bool get sameProfile =>
      profile != null &&
      identical(profile, controller.appModeOwner) &&
      identical(inbox, controller._directInboxOwner) &&
      identical(turn, controller._acceptingIncomingAttachmentIds) &&
      controller.conestActive;

  TransferSession? get currentSession {
    if (!sameProfile ||
        !identical(state, controller._inboundAttachments[id]) ||
        controller._outboundAttachments.containsKey(id)) {
      return null;
    }
    final session = controller._transferSessionById(id);
    if (session == null ||
        session.direction != TransferDirection.inbound ||
        session.state == TransferState.completed ||
        session.state == TransferState.canceled ||
        session.messageId != state.messageId ||
        session.chatDeviceId != state._chatDeviceId ||
        !session.peerDeviceIds.contains(state.peerDeviceId) ||
        !_sameOfferedFile(state.descriptor, session.attachment)) {
      return null;
    }
    return session;
  }

  ContactRecord? get liveSender {
    final original = sender;
    return original == null
        ? null
        : controller._acceptedFileRecipient(original);
  }

  bool _authorized(TransferSession session, ContactRecord peer) {
    if (!controller._outboundReceiptAllowed(id, peer, cancel: true)) {
      return false;
    }
    if (!state.fromOwnDevice) {
      return controller._directFilePeerAllowed(session, peer);
    }
    final held = owner;
    return held != null &&
        controller._transferRecipientMatches(session, peer) &&
        held ==
            controller._historyOwner(peer.deviceId, account: held.account) &&
        controller._ownSyncAllowsChat(state.chatId) &&
        controller._ownTransferAllowed(state);
  }

  ManualFileAction decide(ManualFileStep step, {bool? prepared}) {
    final session = currentSession;
    if (session == null) return ManualFileAction.stop;
    // A held, uninspected restart record must not allocate over its bytes.
    if (step == ManualFileStep.approve &&
        state.partialPath == null &&
        session.relativePath.isNotEmpty) {
      return ManualFileAction.stop;
    }
    final peer = liveSender;
    final authorized = peer != null && _authorized(session, peer);
    if (authorized && !state.fromOwnDevice) {
      parent = controller._findFileParent(
        state.peerDeviceId,
        state.messageId,
        state.descriptor,
        outbound: false,
        previous: parent,
      );
    }
    final large =
        state.descriptor.sizeBytes > MessengerController.maxAttachmentSizeBytes;
    final direct =
        large &&
        authorized &&
        (step == ManualFileStep.prepared || step == ManualFileStep.saved) &&
        controller._hasUsableLargeDirectTransport(peer);
    return manualFileAction(
      step,
      parent: parent?.action ?? CanceledParent.missing,
      live: identical(session, currentSession),
      waiting: state.awaitingAcceptance,
      authorized: authorized,
      own: state.fromOwnDevice,
      duplicate: parent?.duplicate ?? false,
      partial: prepared ?? (state.partialPath != null),
      large: large,
      direct: direct,
    );
  }

  bool mayAllocate() =>
      decide(ManualFileStep.approve) == ManualFileAction.allocate;
}

extension _ConversationManualFiles on MessengerController {
  bool _directFilePeerAllowed(TransferSession session, ContactRecord peer) {
    if (!_transferRecipientMatches(session, peer)) return false;
    final saved = session.relayBlobOffer;
    if (saved != null && !_savedBlobPeerMatches(peer, saved)) return false;
    final anchor = peer.accountAnchorDeviceId;
    if (anchor == null) return true;
    final live = _indexedContactByDeviceId(anchor);
    return live != null &&
        !live.isArchived &&
        !live.pendingVerification &&
        !live.accountRevokedDeviceIds.contains(peer.deviceId);
  }

  Future<void> _approveIncomingFile(
    String id, {
    required bool ignoreStorageReserve,
    bool Function()? reviewCurrent,
  }) async {
    final state = _inboundAttachments[id];
    if (state == null ||
        !state.awaitingAcceptance ||
        _acceptingIncomingAttachmentIds.contains(id)) {
      return;
    }
    // A provider dialog may close while free space or file preparation
    // is pending. Only that exact selection can finish its approval.
    final selected = state.retainedProvider;
    bool permitted() =>
        reviewCurrent == null ||
        (selected != null &&
            identical(selected, state.retainedProvider) &&
            reviewCurrent() &&
            identical(selected, state.retainedProvider));
    if (!permitted()) return;
    final offer = _ManualFile(this, state);
    final action = offer.decide(ManualFileStep.approve);
    if (action == ManualFileAction.stop || !offer.turn.add(id)) return;
    final automatic = state.automaticAdmission;
    appendDebugLog('Accepting incoming attachment $id.');
    try {
      notifyListeners();
      if (!permitted() || offer.decide(ManualFileStep.approve) != action) {
        return;
      }
      // Reopening a held partial through allocation would truncate its
      // verified ranges. A retry must still clear a failed save's error.
      final preparation = action == ManualFileAction.resume
          ? null
          : await _createInboundPartialFile(
              state.descriptor,
              ignoreStorageReserve: ignoreStorageReserve,
              mayPrepare: state.fromOwnDevice ? offer.mayAllocate : null,
              current: reviewCurrent == null
                  ? offer.mayAllocate
                  : () => permitted() && offer.mayAllocate(),
            );
      final path = preparation == null ? state.partialPath : preparation.path;
      final updated = path == null ? null : _now().toUtc();
      final next = offer.decide(
        ManualFileStep.prepared,
        prepared: path != null,
      );
      if (!permitted() || next == ManualFileAction.stop) return;
      if (next == ManualFileAction.waitForStorage) {
        _setTransferSessionState(
          id,
          TransferState.waitingForStorage,
          error: preparation?.error,
          storageReserveBlocked: preparation?.reserveBlocked ?? false,
        );
        return;
      }
      // Past this point the ordinary transfer owns pause, peer fallback
      // and cancellation. Closing its original dialog no longer withdraws it.
      final session = offer.currentSession!;
      state
        ..partialPath = path!
        ..automaticAdmission = false
        ..accepted = true
        ..awaitingAcceptance = false;
      _upsertTransferSession(
        session.copyWith(
          state: state.paused
              ? TransferState.paused
              : next == ManualFileAction.save
              ? TransferState.transferring
              : TransferState.waitingForLan,
          relativePath:
              action == ManualFileAction.resume &&
                  session.relativePath.isNotEmpty
              ? session.relativePath
              : p.join('partial', p.basename(path)),
          updatedAt: updated,
          automaticAdmission: false,
          clearLastError: true,
        ),
      );
      // No request can write into this file before its path and the user's
      // explicit consent have survived a snapshot save.
      await _saveSnapshotSilently(notify: false);
      if (offer.currentSession == null) return;
      notifyListeners();
      if (offer.decide(ManualFileStep.saved) != ManualFileAction.request) {
        return;
      }
      final peer = offer.liveSender;
      if (peer == null) return;
      _scheduleAttachmentRetry(id);
      _startInboundRequestWindow(state, peer);
      if (action == ManualFileAction.allocate) _lookForOtherSources(state);
      _reschedulePolling();
    } catch (error, stackTrace) {
      final session = offer.currentSession;
      if (session == null || (!state.accepted && !permitted())) return;
      appendDebugLog(
        'Could not accept incoming attachment $id: $error\n$stackTrace',
      );
      // Preserve the partial path and bitmap so the next attempt can save
      // the same file without reallocating or losing verified chunks.
      state
        ..accepted = false
        ..awaitingAcceptance = true
        ..automaticAdmission = automatic;
      if (session.automaticAdmission != automatic) {
        _upsertTransferSession(session.copyWith(automaticAdmission: automatic));
      }
      _setTransferSessionState(
        id,
        TransferState.waitingForStorage,
        error: 'Could not prepare this download. Check storage and try again.',
      );
      _setTransientStatus(
        'Could not prepare ${state.descriptor.fileName} for download.',
      );
    } finally {
      offer.turn.remove(id);
      if (offer.currentSession != null) notifyListeners();
    }
  }

  Future<void> _declineIncomingFile(String id) async {
    final state = _inboundAttachments[id];
    if (state == null || !state.awaitingAcceptance) return;
    final offer = _ManualFile(this, state);
    final action = offer.decide(ManualFileStep.reject);
    if (action == ManualFileAction.stop) return;
    final cleanup = <Future<void>>[];
    if (action == ManualFileAction.decline) {
      _retireFileParent(
        state.peerDeviceId,
        state.messageId,
        state.descriptor,
        outbound: false,
        previous: offer.parent,
        declining: cleanup,
      );
    }
    // A unique row was retired by ordinary deletion. A stale record, own
    // device copy, or exact row among duplicates needs its own cleanup.
    if (offer.currentSession != null) {
      _inboundAttachments.remove(id);
      state.retryTimer?.cancel();
      _dropLeftBlobs(id, fromDeviceId: state.peerDeviceId);
      _removeTransferSession(id);
      cleanup.add(
        _deleteAttachmentArtifacts(
          id,
          inbound: state,
          removed: state.descriptor,
        ),
      );
      if (!hasActiveTransfer) _reschedulePolling();
    }
    if (offer.sameProfile &&
        _inboundAttachments[id] == null &&
        _outboundAttachments[id] == null &&
        action != ManualFileAction.forget) {
      final peer = offer.liveSender;
      if (peer != null) unawaited(_sendAttachmentCancel(peer, id));
    }
    await Future.wait(cleanup);
    if (offer.sameProfile) await _saveSnapshotSilently(notify: true);
  }
}
