part of 'messenger_controller.dart';

/// Metadata follows its chat. A file or media choice limits automatic
/// transfers separately. A user's explicit download still requires an
/// eligible chat, an authorized device and the normal resource checks.
extension _OwnFileScope on MessengerController {
  // A file can mix an ordinary sender, providers and sibling devices.
  // Limit only the sibling paths. Keep the ordinary single-source path free
  // of permission lookups and avoid shrinking the per-path block window.
  PeerPathLimit? _ownPullPaths(
    _InboundAttachmentState state, {
    BlockSource? blocked,
    bool hedge = false,
  }) {
    if (blocked == null &&
        !state.fromOwnDevice &&
        !state.sources.hasSecondaryPeer) {
      return null;
    }
    final permission = blocked != null || (hedge && state.awaitingOwnPull)
        ? null
        : _fileSyncPermission;
    return (
      direct: state.fromOwnDevice || blocked?.id == state.peerDeviceId
          ? null
          : state.peerDeviceId,
      maximum: permission == null || !permission.allowed
          ? 0
          : permission.maxPaths,
    );
  }

  /// A fast first block does not shorten the timeout below the receiver's
  /// own pacing delay. Slower measured routes retain their existing margin.
  double? _ownPullRetryRate(_InboundAttachmentState state) {
    final measured = state.bytesPerSecond;
    if (!state.fromOwnDevice ||
        measured == null ||
        !measured.isFinite ||
        measured <= 0) {
      return measured;
    }
    final cap = _fileSyncPermission.bytesPerSecond;
    return cap == null || measured <= cap ? measured : cap.toDouble();
  }

  /// Pay once per emitted block request. A delayed request does not yet
  /// own a source lease, quota, timeout or hedge slot. The daily charge
  /// still occurs at verified receipt, independent of the selected path.
  bool _paceOwnPull(
    _InboundAttachmentState state,
    BlockSource source,
    int index,
  ) {
    if (source.route != SourceRoute.peer) return true;
    final peer = _indexedContactByDeviceId(source.id);
    if (peer == null) return false;
    if (!peer.ownDevice) {
      return !state.fromOwnDevice && source.id == state.peerDeviceId;
    }
    final owner = _contactApprovalOwner;
    final network = _blockNetwork;
    final file = state.descriptor;
    final now = _now();
    final permission = _fileSyncPermission;
    if (owner == null ||
        !permission.allowed ||
        index < 0 ||
        index >= file.effectiveChunkCount ||
        !state.sources.allowsPath(source, _ownPullPaths(state)) ||
        !_ownFileRequestCurrent(peer, state) ||
        !state.sources.contains(source) ||
        state.sources.requestTurn(index, source) != null ||
        !identical(owner, _contactApprovalOwner) ||
        !identical(network, _blockNetwork)) {
      return false;
    }
    final bytes = min(file.chunkSize, file.sizeBytes - index * file.chunkSize);
    final budget = _quotaForCurrentProfile()?.filePullDelay(bytes, now);
    final wait = budget == Duration.zero
        ? _ownPullPacer.tryNow(bytes, permission.bytesPerSecond)
        : budget;
    state.awaitingOwnPull = wait != Duration.zero;
    if (wait == Duration.zero) {
      if (state.fromOwnDevice && state.retryTimer == null) {
        _scheduleAttachmentRetry(file.id);
      }
      return true;
    }

    // A file that is waiting only on local capacity has no slow source.
    if (state.fromOwnDevice && !state.sources.hasRequests) {
      state.retryTimer?.cancel();
      state.retryTimer = null;
      state.nextRetryAt = null;
    }
    // A locked ledger cannot recover by polling. Opening a verified vault
    // replaces the entire state. Ordinary senders can still fill the range.
    if (wait == null) return false;

    void refill() {
      if (_historyInactive ||
          !conestActive ||
          !identical(owner, _contactApprovalOwner) ||
          !identical(network, _blockNetwork) ||
          !identical(_inboundAttachments[file.id], state) ||
          state.paused ||
          !state.accepted ||
          state.awaitingAcceptance ||
          state.finalizing ||
          state.recoverCheckpoint ||
          state.retryFinalCheckpoint ||
          state.partialPath == null) {
        return;
      }
      state.awaitingOwnPull = false;
      final sender = _indexedContactByDeviceId(state.peerDeviceId);
      if (sender != null) _startInboundRequestWindow(state, sender);
    }

    final simulate = ownPullTimerForTesting;
    if (simulate == null) {
      state.wakeups.requestRefill(refill, wait: wait);
    } else {
      simulate(wait, refill);
    }
    return false;
  }

  bool _automaticOwnFile(
    String chat,
    AttachmentDescriptor file, {
    bool history = false,
    DateTime? messageTime,
  }) {
    return _ownFileAllowed(
      chat,
      file,
      history: history,
      messageTime: messageTime,
    );
  }

  bool _ownFileAllowed(
    String chat,
    AttachmentDescriptor file, {
    bool history = false,
    bool manual = false,
    DateTime? messageTime,
  }) {
    final snapshot = _snapshot;
    final me = identity;
    if (me == null) return false;
    final prefs = _effectiveHistoryLimits(me);
    final media =
        !manual &&
        !prefs.legacyDefaults &&
        AutomaticDownloads.categoryFor(
              mimeType: file.mimeType,
              voice: file.voiceMetadata != null,
              asFile: file.presentation == AttachmentPresentation.file,
            ) !=
            DownloadCategory.file;
    final allowed = prefs.allowsFile(
      saved: chat == 'saved' || chat == me.deviceId,
      media: media,
      history: history,
      manual: manual,
      descriptor: file.createdAt,
      message: messageTime,
      clock: _now,
    );
    return allowed &&
        identical(snapshot, _snapshot) &&
        identical(prefs, _effectiveHistoryLimits(me));
  }

  bool _ownFileCurrent(String chat, String id, AttachmentDescriptor file) {
    final message = _messageById(chat, id);
    return message != null &&
        !message.deleted &&
        identical(message.attachment, file) &&
        _automaticOwnFile(chat, file, messageTime: message.createdAt);
  }

  bool _ownTransferAllowed(_InboundAttachmentState state) {
    if (!conestActive ||
        _historyInactive ||
        !_fileSyncPermission.allowed ||
        !identical(_inboundAttachments[state.descriptor.id], state)) {
      return false;
    }
    final snapshot = _snapshot;
    final original = _messageById(state.chatId, state.messageId);
    final file = original?.attachment;
    // A resumed descriptor and its message may have been decoded separately.
    // Keep a manual download bound to its live row just like an automatic one.
    if (original == null ||
        original.deleted ||
        file == null ||
        file.id != state.descriptor.id ||
        file.fileHashBase64 != state.descriptor.fileHashBase64 ||
        file.sizeBytes != state.descriptor.sizeBytes ||
        !file.createdAt.isAtSameMomentAs(state.descriptor.createdAt) ||
        file.mimeType != state.descriptor.mimeType ||
        file.presentation != state.descriptor.presentation ||
        (file.voiceMetadata == null) !=
            (state.descriptor.voiceMetadata == null)) {
      return false;
    }
    return _ownFileAllowed(
          state.chatId,
          state.descriptor,
          manual: !state.automaticAdmission,
          messageTime: original.createdAt,
        ) &&
        conestActive &&
        identical(snapshot, _snapshot);
  }

  bool _ownFileAdvertisementAllowed(String id) {
    if (!_locallyAvailableAttachments.contains(id)) return false;
    final message = messageForAttachment(id);
    final file = message?.attachment;
    if (message == null || file == null || message.deleted) return false;
    final chat = message.outbound
        ? message.recipientDeviceId
        : message.senderDeviceId;
    return _automaticOwnFile(chat, file, messageTime: message.createdAt);
  }

  bool _ownFileRequestCurrent(
    ContactRecord peer,
    _InboundAttachmentState state,
  ) {
    if (!peer.ownDevice) return !state.fromOwnDevice;
    if (!_ownTransferAllowed(state)) return false;
    final owner = _historyOwner(peer.deviceId, account: peer.accountId);
    return conestActive &&
        owner != null &&
        owner.encryption == peer.publicKeyBase64 &&
        owner.signing == peer.signingPublicKeyBase64;
  }
}

extension OwnPullPacingTests on MessengerController {
  @visibleForTesting
  void setOwnPullClockForTesting(
    DateTime Function() now,
    Timer Function(Duration, void Function()) timer,
  ) {
    _ownPullPacer = SyncPacer(now: now);
    ownPullTimerForTesting = timer;
  }
}
