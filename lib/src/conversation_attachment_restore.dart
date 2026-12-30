part of 'messenger_controller.dart';

/// One startup pass. Keep the synchronous path for pending offers and
/// perform filesystem work only for a canonical, authorized partial.
final class _TransferRecovery {
  _TransferRecovery(this.controller, this.inventory, this.live)
    : sessions = controller._snapshot.transferSessions;

  final MessengerController controller;
  final _StartupInventory inventory;
  final bool Function() live;
  final List<TransferSession> sessions;
  final _counts = <String, int>{};
  late final _slots = _index();

  Map<String, int> _index() {
    final slots = <String, int>{};
    for (var i = 0; i < sessions.length; i++) {
      final session = sessions[i];
      slots[session.id] = slots.containsKey(session.id) ? -1 : i;
      if ((session.direction == TransferDirection.inbound &&
              session.relativePath.isEmpty) ||
          session.chatDeviceId != null) {
        continue;
      }
      final peer = session.peerDeviceIds.firstOrNull;
      if (peer != null) _counts[peer] = (_counts[peer] ?? 0) + 1;
    }
    return slots;
  }

  bool _current(TransferSession session) {
    if (!live()) return false;
    final slot = _slots[session.id];
    final rows = controller._snapshot.transferSessions;
    return slot != null &&
        slot >= 0 &&
        slot < rows.length &&
        identical(rows[slot], session);
  }

  FutureOr<TransferSession?> restore(
    TransferSession session,
    ContactRecord contact,
  ) {
    final id = session.id;
    final slot = _slots[id];
    if (slot == null || slot < 0 || id != session.attachment.id) {
      // An ID shared by multiple journals cannot own an active slot.
      return session;
    }
    bool current() => _current(session);

    final own = session.chatDeviceId != null;
    final peer = contact.deviceId;
    final legacyPaused =
        session.state == TransferState.paused &&
        !session.pausedByMe &&
        !session.pausedByPeer;
    final paused = legacyPaused || session.pausedByPeer || session.pausedByMe;
    _FileParent? parent;
    PartialAction decide(PartialObservation seen) {
      var authorized = false;
      if (seen == PartialObservation.canonical ||
          seen == PartialObservation.missing ||
          seen == PartialObservation.wrongLength ||
          seen == PartialObservation.ready) {
        if (!current()) return PartialAction.stop;
        final sender = controller._acceptedFileRecipient(contact);
        authorized =
            sender != null &&
            session.peerDeviceIds.singleOrNull == peer &&
            (own
                ? sender.ownDevice &&
                      controller._transferRecipientMatches(session, sender)
                : controller._directFilePeerAllowed(session, sender));
        if (authorized && !own) {
          parent = controller._findFileParent(
            peer,
            session.messageId,
            session.attachment,
            outbound: false,
            previous: parent,
            // Amortize an immutable table only for a backlog in this chat.
            completeOrdinals: (_counts[peer] ?? 0) >= 16,
          );
        }
      }
      return partialAction(
        seen,
        parent: parent?.action ?? CanceledParent.missing,
        live: current(),
        authorized: authorized,
        own: own,
        duplicate: parent?.duplicate ?? false,
        paused: paused,
        waiting: session.state == TransferState.waitingForStorage,
      );
    }

    final checkpoint = controller._restoreFileCheckpoint(session);
    final relative = session.relativePath;
    late final expected = p.join('partial', '${inventory.idName(id)}.part');
    final observation = checkpoint == FileRecovery.verify
        ? PartialObservation.finalBitmap
        : checkpoint == FileRecovery.restart
        ? PartialObservation.invalidBitmap
        : relative.isEmpty
        ? PartialObservation.noPartial
        : session.sourceKind == TransferSourceKind.partialFile &&
              relative == expected
        ? PartialObservation.canonical
        : PartialObservation.unbound;
    final initial = decide(observation);
    TransferSession? publish(PartialAction action, {String? path}) {
      if (action == PartialAction.stop || !current()) return null;
      var restored = session;
      if (action == PartialAction.restart) {
        restored = controller._restartFileCheckpoint(session);
      } else if (action == PartialAction.reset ||
          action == PartialAction.retireInvalid) {
        restored = session.copyWith(
          state: TransferState.pending,
          relativePath: '',
          completedChunks: const <int>[],
          bytesTransferred: 0,
          automaticAdmission: false,
          storageReserveBlocked: false,
          updatedAt: controller._now().toUtc(),
          lastError:
              'Previous partial download data was unavailable. Tap Download to restart.',
        );
        controller.appendDebugLog(
          'Reset inbound $id: partial data was missing or invalid.',
        );
      }
      if (!current()) return null;
      final verify = action == PartialAction.verify;
      final held = action == PartialAction.hold;
      final accepted =
          verify ||
          action == PartialAction.resume ||
          action == PartialAction.pause;
      // A stale journal cannot hide a replacement's completed cache entry.
      if (!held || path != null) {
        controller._locallyAvailableAttachments.remove(id);
      }
      final state =
          _InboundAttachmentState(
              messageId: session.messageId,
              peerDeviceId: peer,
              descriptor: session.attachment,
              partialPath: path,
              awaitingAcceptance: !accepted,
              automaticAdmission: accepted && restored.automaticAdmission,
              accepted: accepted,
              receivedChunks: restored.completedChunks,
              chatDeviceId: session.chatDeviceId,
              now: controller._now,
            )
            ..recoverCheckpoint = verify
            ..pausedByMe = session.pausedByMe || legacyPaused
            ..pausedByPeer = session.pausedByPeer;
      controller._inboundAttachments[id] = state;
      controller._applyDownloadCost(state);
      if (!current() || !identical(controller._inboundAttachments[id], state)) {
        return null;
      }
      final offer = restored.relayBlobOffer;
      if (!held && !verify && offer != null && offer['attachmentId'] == id) {
        controller._attachRelaySources(contact, state, offer, restoring: true);
      }
      if (action == PartialAction.resume &&
          state.accepted &&
          !state.paused &&
          current() &&
          identical(controller._inboundAttachments[id], state)) {
        controller._scheduleAttachmentRetry(id);
        controller._startInboundRequestWindow(state, contact);
        controller._lookForOtherSources(state);
      }
      return restored;
    }

    if (initial != PartialAction.inspect) {
      return publish(
        initial,
        path: initial == PartialAction.verify
            ? p.join(inventory.root.path, expected)
            : null,
      );
    }

    Future<TransferSession?> inspect() async {
      final file = File(p.join(inventory.root.path, expected));
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        return publish(decide(PartialObservation.missing));
      }
      if (type != FileSystemEntityType.file ||
          decide(PartialObservation.canonical) != PartialAction.inspect) {
        return publish(PartialAction.hold);
      }
      final bytes = await file.length();
      final ready = bytes == session.attachment.sizeBytes;
      final action = decide(
        ready ? PartialObservation.ready : PartialObservation.wrongLength,
      );
      if (action == PartialAction.retireInvalid) {
        try {
          await file.delete();
        } on FileSystemException {
          // Reset the invalid journal even if another cleanup won the race.
        }
      }
      final retainPath =
          action == PartialAction.resume ||
          action == PartialAction.pause ||
          (action == PartialAction.hold &&
              ready &&
              session.state == TransferState.waitingForStorage);
      return publish(action, path: retainPath ? file.path : null);
    }

    return inspect();
  }
}

extension _ConversationTransferCancel on MessengerController {
  Future<void> _cancelIncomingFile(String id) async {
    final state = _inboundAttachments[id];
    if (state == null) return;
    final offer = _ManualFile(this, state);
    final now = _now().toUtc();
    final session = offer.currentSession;
    if (session == null) return;
    final peer = offer.liveSender;
    final authorized = peer != null && offer._authorized(session, peer);
    final parent = authorized && !state.fromOwnDevice
        ? _findFileParent(
            state.peerDeviceId,
            state.messageId,
            state.descriptor,
            outbound: false,
          )
        : null;
    final action = partialAction(
      PartialObservation.cancel,
      parent: parent?.action ?? CanceledParent.missing,
      live: identical(session, offer.currentSession),
      authorized: authorized,
      own: state.fromOwnDevice,
      duplicate: parent?.duplicate ?? false,
      paused: state.paused,
      waiting: state.awaitingAcceptance,
    );
    if (action == PartialAction.stop) return;
    if (action == PartialAction.cancelDirect) {
      _retireFileParent(
        state.peerDeviceId,
        state.messageId,
        state.descriptor,
        outbound: false,
        previous: parent,
        markCanceled: true,
      );
      if (!identical(session, offer.currentSession)) return;
    }
    _inboundAttachments.remove(id);
    state.retryTimer?.cancel();
    _upsertTransferSession(
      session.copyWith(
        state: TransferState.canceled,
        clearLastError: true,
        updatedAt: now,
      ),
    );
    _completeDebugFileTestFromLocalFailure(
      id,
      'The local transfer was canceled.',
    );
    final local = action == PartialAction.cancelLocal;
    final retiring = _deleteAttachmentArtifacts(
      id,
      inbound: state,
      removed: local ? state.descriptor : null,
    );
    if (!local && peer != null && offer.sameProfile) {
      unawaited(_sendAttachmentCancel(peer, id));
    }
    await Future.wait([
      retiring,
      if (offer.sameProfile)
        _saveSnapshotSilently(notify: true, retryOnFlush: true),
    ]);
  }
}
