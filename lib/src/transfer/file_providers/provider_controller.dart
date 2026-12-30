part of '../../messenger_controller.dart';

/// A descriptor pinned by the file owner. The download owner is minted
/// only after the pairwise attachment envelope has been authenticated.
final class _RetainedCopyAccess implements ProviderAccess {
  _RetainedCopyAccess(this._descriptor, this._current);
  final ProviderDescriptor _descriptor;
  final bool Function() _current;

  @override
  String get recipientId => _descriptor.recipientId;

  @override
  bool authenticates(ProviderDescriptor descriptor) =>
      identical(_descriptor, descriptor) && _current();

  @override
  bool allowsRetention(ProviderDescriptor descriptor) =>
      authenticates(descriptor);

  @override
  bool isMember(String groupId, String membershipId, String recipientId) =>
      false;
}

/// One locally authenticated, revocable alternative for a pending direct
/// transfer. Never serialized. The journal tracks only verified file blocks.
sealed class _RetainedOffer {
  _RetainedOffer({
    required this.profile,
    required this.sender,
    required this.message,
    required this.kind,
    required this.block,
  });
  final Object profile;
  final ContactRecord sender;
  final ChatMessage message;
  final TransportKind kind;
  final BlockSource block;
  final token = Object();
  int get count;
  bool get resumable;
  bool get hasReaders;
  bool permitted(String recipient, int nowMs);
  bool ownedBy(Object account, int index);
  void cancel();
}

final class _SealedRetainedOffer extends _RetainedOffer {
  _SealedRetainedOffer({
    required super.profile,
    required super.sender,
    required super.message,
    required this.pieces,
    required this.authenticatesPiece,
    required this.access,
    this.release,
    required super.kind,
  }) : expiresAtMs = pieces
           .map((piece) => piece.descriptor.expiresAtMs)
           .reduce(min),
       super(block: BlockSource.retained(pieces.first.descriptor.providerId));

  final List<RetainedPiece> pieces;
  final bool Function(RetainedPiece, String)? authenticatesPiece;
  final int expiresAtMs;
  ProviderDescriptor get descriptor => pieces.first.descriptor;
  final ProviderAccess access;
  bool get personalMail =>
      kind == TransportKind.deltaChat && access is _RetainedCopyAccess;
  final void Function()? release;
  final readers = <int, ProviderSession>{};
  @override
  int get count => pieces.length;
  @override
  bool get resumable => authenticatesPiece != null;
  @override
  bool get hasReaders => readers.isNotEmpty;
  @override
  bool permitted(String recipient, int nowMs) =>
      descriptor.recipientId == recipient && expiresAtMs > nowMs;
  @override
  bool ownedBy(Object account, int index) =>
      pieces[index].source.ownedBy(account, descriptor.providerId);
  @override
  void cancel() {
    release?.call();
    for (final reader in readers.values.toList(growable: false)) {
      reader.cancel();
    }
    readers.clear();
  }
}

extension RetainedProviderController on MessengerController {
  // A single paced trial per selected mailbox. The outbound state owns the
  // lease, including cancellation during source preparation.
  static final _submitting = Expando<_OutboundAttachmentState>();

  // The saved address is enough for local proof lookup. Commands require
  // the exact selected channel and a still-attached carrier, even while
  // an account is being stopped and replaced under the same address.
  EmailCarrierChannel? get _retainedEmailAccount {
    const kind = TransportKind.deltaChat;
    final channel = _emailChannel;
    return channel != null &&
            channel.state != EmailCarrierState.stopped &&
            channel.config.mail == _snapshot._carrierOwner(kind) &&
            identical(channel, _carrierTransports[kind]?.channel)
        ? channel
        : null;
  }

  bool _retainedContactAllowed(ContactRecord peer) =>
      !peer.isHiddenDevice &&
      peer.canSendOutbound &&
      !peer.accountKeysDiffer &&
      peer.unverifiedPublicKeyBase64 == null &&
      peer.accountId.isNotEmpty &&
      peer.publicKeyBase64.isNotEmpty &&
      peer.signingPublicKeyBase64?.isNotEmpty == true &&
      peer.accountRevokedDeviceIds.length <= maxRevokedDevices &&
      !peer.accountRevokedDeviceIds.contains(peer.deviceId);

  bool _retainedPolicyAllows(ContactRecord peer, TransportKind kind, int size) {
    final settings = identity?.connectivity;
    if (settings == null || !conestActive) return false;
    final policy = peer.routing.effectivePolicy(kind, settings);
    final content = fileContentClass(size);
    return (policy == TransportPolicy.automatic ||
            policy == TransportPolicy.preferred) &&
        !settings.contentRefusals.refuses(kind, content) &&
        !peer.routing.contentRefusals.refuses(kind, content) &&
        !peer.peerContentRefusals.refuses(kind, content);
  }

  /// Name the sealed object on the same bounded worker that encrypts it.
  /// This is a one-block offer, so its plaintext hash must be the file hash.
  /// Each account still independently checks the sealed snapshot at handoff.
  Future<({EncryptedAttachmentBlock block, String digest})?>
  _prepareRetainedBlock(_OutboundAttachmentState state) async {
    final file = state.descriptor;
    if (file.protocolVersion != 2 ||
        file.chunkCount != 1 ||
        file.chunkSize != MessengerController._attachmentChunkSize ||
        file.chunkHashes.isNotEmpty ||
        file.sizeBytes <= 0 ||
        file.sizeBytes > file.chunkSize) {
      return null;
    }
    late final String digest;
    final block = await _readOutboundAttachmentBlock(
      state,
      0,
      onBlobHash: (name) => digest = name,
    );
    if (!identical(file, state.descriptor) ||
        base64Encode(block.hash) != file.fileHashBase64 ||
        block.ciphertext.length != file.sizeBytes + 16) {
      return null;
    }
    return (block: block, digest: digest);
  }

  /// The signature refers to one immutable sealed piece. Independently
  /// bind it to a paired recipient, a current profile and the ordinary
  /// outgoing file row. Only a digest of this binding enters the vault.
  ({String scope, String mailbox, ChatMessage message})? _retainedMail(
    String messageId,
    ProviderDescriptor descriptor,
  ) => _retainedDirect(messageId, descriptor, TransportKind.deltaChat);

  ({String scope, String mailbox, ChatMessage message})? _retainedDirect(
    String messageId,
    ProviderDescriptor descriptor,
    TransportKind kind,
  ) {
    final me = identity;
    final provider = switch (kind) {
      TransportKind.deltaChat => 'email',
      TransportKind.xmpp => 'xmpp',
      _ => null,
    };
    if (!_vaultStore.enableProviderReservationTrial ||
        _disposed ||
        _contactApprovalOwner == null ||
        _historyClosing ||
        me == null ||
        descriptor.providerId != provider ||
        descriptor.groupId != null ||
        descriptor.expiresAtMs <= _now().millisecondsSinceEpoch ||
        messageId.isEmpty) {
      return null;
    }
    final mailbox = _snapshot._carrierOwner(kind);
    final peer = _contactByDeviceId(descriptor.recipientId);
    if (mailbox == null ||
        peer == null ||
        peer.deviceId == me.deviceId ||
        !_retainedContactAllowed(peer)) {
      return null;
    }
    final message = _messageById(peer.deviceId, messageId);
    final file = message?.attachment;
    final packed =
        kind == TransportKind.xmpp && descriptor.objectId == XmppBlocks.object;
    if (message == null ||
        !message.outbound ||
        message.deleted ||
        message.untrusted ||
        message.state == DeliveryState.canceled ||
        message.senderDeviceId != me.deviceId ||
        message.recipientDeviceId != peer.deviceId ||
        message.groupFile != null ||
        message.groupHistoryEventId != null ||
        message.groupHistoryClaimed ||
        file == null ||
        file.id != descriptor.transferId ||
        file.protocolVersion != 2 ||
        file.chunkSize != MessengerController._attachmentChunkSize ||
        file.chunkHashes.isNotEmpty ||
        file.sizeBytes <= 0 ||
        file.fileHashBase64.length != 44 ||
        file.encryptionKeyBase64.length != 44 ||
        file.noncePrefixBase64.length != 24 ||
        (packed
            ? descriptor.length !=
                  XmppBlocks.wireBytes(
                    file.sizeBytes,
                    file.chunkSize,
                    file.chunkCount,
                  )
            : file.chunkCount != 1 ||
                  file.sizeBytes > file.chunkSize ||
                  descriptor.length != file.sizeBytes + 16)) {
      return null;
    }
    if (!_retainedPolicyAllows(peer, kind, file.sizeBytes)) {
      return null;
    }
    final scope = _historyStamp([
      'provider-delivery-v1',
      me.accountId,
      me.deviceId,
      me.publicKeyBase64,
      me.signingPublicKeyBase64,
      me.accountKeyPublicBase64,
      peer.accountId,
      peer.deviceId,
      peer.publicKeyBase64,
      peer.signingPublicKeyBase64,
      peer.pairingRequestId,
      peer.revivedAt?.microsecondsSinceEpoch,
      messageId,
      file.id,
      file.fileHashBase64,
      file.sizeBytes,
      file.noncePrefixBase64,
      file.encryptionKeyBase64,
    ]);
    return (scope: scope, mailbox: mailbox, message: message);
  }

  /// A local reconciliation only. A provider acceptance or an uncertain
  /// handoff is never a recipient receipt. Only the original file's
  /// verified completion can advance that row to delivered or read.
  Future<({ProviderClaimState submission, bool recipientConfirmed})?>
  retainedEmailDelivery({
    required String messageId,
    required ProviderDescriptor descriptor,
    required ProviderAccess access,
  }) async {
    final generation = _contactApprovalGeneration;
    try {
      bool permitted() =>
          access.recipientId == descriptor.recipientId &&
          access.authenticates(descriptor) &&
          access.allowsRetention(descriptor) &&
          identical(generation, _contactApprovalGeneration);
      final target = _retainedMail(messageId, descriptor);
      if (target == null || !permitted()) return null;
      final claims = _vaultStore.providerReservationsFor(
        identity!,
        target.mailbox,
      );
      final window = ProviderCoordinator.plan(
        sealedBytes: descriptor.length,
        remainingMs: descriptor.expiresAtMs - _now().millisecondsSinceEpoch,
      );
      if (claims == null || window == null) return null;
      final submission = await claims
          .inspect(descriptor, scope: target.scope)
          .timeout(Duration(milliseconds: window.timeoutMs));
      if (submission == null || !permitted()) return null;
      final current = _retainedMail(messageId, descriptor);
      if (current == null ||
          current.scope != target.scope ||
          current.mailbox != target.mailbox ||
          !claims.currentFor(target.mailbox)) {
        return null;
      }
      final state = current.message.state;
      return (
        submission: submission,
        recipientConfirmed:
            (submission == ProviderClaimState.accepted ||
                submission == ProviderClaimState.uncertain) &&
            (state == DeliveryState.delivered || state == DeliveryState.read),
      );
    } catch (_) {
      return null;
    }
  }

  /// Explicitly submit the existing scheduler's sealed block, using the
  /// selected account owner's independent signature, pacing and consent.
  /// Does not advertise a new route, grant delivery or schedule retries.
  Future<MailSubmission> submitRetainedEmail({
    required String messageId,
    required ProviderDescriptor descriptor,
    required AccountSmtp account,
    required ProviderAccess access,
  }) => _submitRetainedEmail(
    messageId: messageId,
    descriptor: descriptor,
    account: account,
    access: access,
  );

  Future<MailSubmission> _submitRetainedEmail({
    required String messageId,
    required ProviderDescriptor descriptor,
    required AccountSmtp account,
    required ProviderAccess access,
    EncryptedAttachmentBlock? prepared,
    RetainedEmailAttachment? trial,
    bool Function()? consent,
    void Function(ProviderSubmission)? onStarted,
    bool enrollFresh = false,
  }) async {
    final generation = _contactApprovalGeneration;
    final id = descriptor.transferId;
    final state = _outboundAttachments[id];
    final channel = _retainedEmailAccount;
    if (state == null ||
        channel == null ||
        !identical(state.retainedTrial, trial) ||
        state.servesOwnDevice ||
        state.lanOnly ||
        state.requiresLan ||
        state.messageId != messageId ||
        state.peerDeviceId != descriptor.recipientId) {
      return MailSubmission.skipped;
    }
    try {
      final target = _retainedMail(messageId, descriptor);
      if (target == null ||
          !target.message.state.awaitsRecipientAck ||
          (!identical(state.descriptor, target.message.attachment) &&
              jsonEncode(state.descriptor.toJson()) !=
                  jsonEncode(target.message.attachment!.toJson()))) {
        return MailSubmission.skipped;
      }
      final claims = _vaultStore.providerReservationsFor(
        identity!,
        target.mailbox,
      );
      final window = ProviderDeadline.start(
        nowMs: () => _now().millisecondsSinceEpoch,
        sealedBytes: descriptor.length,
        expiresAtMs: descriptor.expiresAtMs,
      );
      if (claims == null || window == null) return MailSubmission.skipped;
      late final ProviderSubmission submission;
      bool current() {
        if (!window.current ||
            consent?.call() == false ||
            !identical(channel, account.incarnation) ||
            !claims.currentFor(account.mailbox) ||
            !identical(channel, _retainedEmailAccount) ||
            channel.config.mail != target.mailbox ||
            !identical(generation, _contactApprovalGeneration) ||
            !identical(state, _outboundAttachments[id]) ||
            !identical(state.retainedTrial, trial) ||
            !identical(submission, state.retainedSubmission) ||
            !identical(state, _submitting[channel]) ||
            !_isActiveOutbound(state.peerDeviceId, id) ||
            state.paused ||
            state.peerVerifying) {
          return false;
        }
        final live = _retainedMail(messageId, descriptor);
        return live != null &&
            live.scope == target.scope &&
            live.mailbox == target.mailbox &&
            live.message.state.awaitsRecipientAck &&
            window.current;
      }

      bool allowed() =>
          access.recipientId == descriptor.recipientId &&
          access.authenticates(descriptor) &&
          access.allowsRetention(descriptor) &&
          account.permits(descriptor) &&
          current();
      submission = ProviderSubmission.vaultEmail(
        descriptor: descriptor,
        account: account,
        reservations: claims,
        transferScope: target.scope,
        access: access,
        active: current,
        nowMs: () => _now().millisecondsSinceEpoch,
      );
      if (state.retainedSubmission != null || _submitting[channel] != null) {
        return MailSubmission.uncertain;
      }
      state.retainedSubmission = submission;
      _submitting[channel] = state;
      Future<MailSubmission> issue() async {
        onStarted?.call(submission);
        if (!allowed()) return MailSubmission.skipped;
        var status = await claims.inspect(descriptor, scope: target.scope);
        if (status == null && enrollFresh && allowed()) {
          // Only a new, explicitly enabled profile can enroll. Lost or
          // restored evidence cannot be replaced by an empty outbox.
          if (await _vaultStore.initializeProviderReservations() && allowed()) {
            status = await claims.inspect(descriptor, scope: target.scope);
          }
        }
        if (status != ProviderClaimState.available) {
          return MailSubmission.uncertain;
        }
        if (!allowed()) return MailSubmission.skipped;
        final block = prepared ?? await _readOutboundAttachmentBlock(state, 0);
        if (base64Encode(block.hash) != state.descriptor.fileHashBase64 ||
            !allowed()) {
          return MailSubmission.skipped;
        }
        return submission.send(block.ciphertext);
      }

      final timer = window.arm(submission.cancel);
      try {
        return await Future.any([
          issue(),
          submission.stopped.then((_) => MailSubmission.uncertain),
        ]);
      } finally {
        timer.cancel();
        if (identical(state.retainedSubmission, submission)) {
          state.retainedSubmission = null;
          if (identical(_submitting[channel], state)) {
            _submitting[channel] = null;
          }
        }
      }
    } catch (_) {
      return MailSubmission.uncertain;
    }
  }

  /// Only the independent offer owner can bind a selected account to this
  /// local transfer. A stored message or URI alone never enables a source.
  /// The returned cancellation is scoped to this offer, including when a
  /// later selection has the same provider, attachment and digest.
  void Function()? offerRetainedProvider({
    required String senderDeviceId,
    required String messageId,
    required ProviderDescriptor descriptor,
    required RetainedProviderSource source,
    required ProviderAccess access,
    void Function()? release,
  }) {
    final file = _inboundAttachments[descriptor.transferId]?.descriptor;
    if (file == null || file.chunkCount != 1) return null;
    return _offerRetainedPieces(
      senderDeviceId: senderDeviceId,
      messageId: messageId,
      pieces: [
        RetainedPiece(
          index: 0,
          plainHashBase64: file.fileHashBase64,
          descriptor: descriptor,
          source: source,
        ),
      ],
      access: access,
      release: release,
    );
  }

  /// Explicitly bind a complete ordered set of already cached objects.
  /// The independent owner authenticates the position and plaintext
  /// digest as well as each sealed descriptor. Restart needs a fresh grant.
  void Function()? offerRetainedBlocks({
    required String senderDeviceId,
    required String messageId,
    required List<RetainedPiece> pieces,
    required ProviderAccess access,
    required bool Function(RetainedPiece piece, String fileHashBase64)
    authenticatesPiece,
  }) {
    if (pieces.isEmpty ||
        pieces.length >
            MessengerController.maxAttachmentSizeBytes ~/
                MessengerController._attachmentChunkSize ||
        pieces.first.descriptor.providerId != 'matrix') {
      return null;
    }
    return _offerRetainedPieces(
      senderDeviceId: senderDeviceId,
      messageId: messageId,
      pieces: List<RetainedPiece>.unmodifiable(pieces),
      access: access,
      authenticatesPiece: authenticatesPiece,
    );
  }

  void Function()? _offerRetainedPieces({
    required String senderDeviceId,
    required String messageId,
    required List<RetainedPiece> pieces,
    required ProviderAccess access,
    bool Function(RetainedPiece, String)? authenticatesPiece,
    void Function()? release,
  }) {
    if (!_vaultStore.enableProviderReservationTrial ||
        _disposed ||
        _contactApprovalOwner == null ||
        _historyClosing ||
        !conestActive) {
      return null;
    }
    final descriptor = pieces.first.descriptor;
    final kind = switch (descriptor.providerId) {
      'email' => TransportKind.deltaChat,
      'xmpp' => TransportKind.xmpp,
      'matrix' => TransportKind.matrix,
      _ => null,
    };
    final id = descriptor.transferId;
    final state = _inboundAttachments[id];
    if (kind == null ||
        state == null ||
        state.messageId != messageId ||
        state.peerDeviceId != senderDeviceId ||
        _acceptingIncomingAttachmentIds.contains(id)) {
      return null;
    }
    final sender = _contactByDeviceId(senderDeviceId);
    final message = _messageById(senderDeviceId, messageId);
    final file = state.descriptor;
    final advertised = message?.attachment;
    if (sender == null ||
        message == null ||
        advertised == null ||
        file.protocolVersion != 2 ||
        file.chunkSize != MessengerController._attachmentChunkSize ||
        file.chunkCount != pieces.length ||
        file.chunkHashes.isNotEmpty ||
        (pieces.length == 1 &&
            pieces.single.plainHashBase64 != file.fileHashBase64) ||
        // The journal and the chat recreate separate objects on restart.
        // Compare once before binding either of them to the new attempt.
        (!identical(advertised, file) &&
            jsonEncode(advertised.toJson()) != jsonEncode(file.toJson()))) {
      return null;
    }
    final previous = state.retainedProvider;
    final offer = _SealedRetainedOffer(
      profile: _contactApprovalGeneration,
      sender: sender,
      message: message,
      pieces: pieces,
      authenticatesPiece: authenticatesPiece,
      access: access,
      release: release,
      kind: kind,
    );
    try {
      if (!_retainedAllowed(state, offer)) return null;
      final objects = <String>{};
      for (var index = 0; index < pieces.length; index++) {
        final piece = pieces[index];
        final d = piece.descriptor;
        if (piece.index != index ||
            d.transferId != id ||
            d.providerId != descriptor.providerId ||
            d.recipientId != descriptor.recipientId ||
            d.groupId != null ||
            !objects.add(d.objectId) ||
            d.length !=
                AttachmentPolicy.retainedPieceBytes(
                  file.sizeBytes,
                  file.chunkSize,
                  file.chunkCount,
                  index,
                ) ||
            piece.plainHashBase64.length != 44 ||
            base64Decode(piece.plainHashBase64).length != 32 ||
            !_retainedAllowed(state, offer, index: index) ||
            access.recipientId != d.recipientId ||
            !access.authenticates(d) ||
            !access.allowsRetention(d) ||
            authenticatesPiece?.call(piece, file.fileHashBase64) == false ||
            !identical(state.retainedProvider, previous)) {
          return null;
        }
      }
      if (!_retainedAllowed(state, offer) ||
          !identical(state.retainedProvider, previous)) {
        return null;
      }
    } catch (_) {
      return null;
    }
    if (previous != null) _removeRetained(state, previous);
    // Cancellation may synchronously install another selection.
    if (!_retainedAllowed(state, offer) || state.retainedProvider != null) {
      return null;
    }
    state.retainedProvider = offer;
    if (state.accepted &&
        !state.awaitingAcceptance &&
        state.partialPath != null) {
      _startInboundRequestWindow(state, sender);
    }
    final token = offer.token;
    return () {
      final current = _inboundAttachments[id];
      final held = current?.retainedProvider;
      if (current == null || held == null || !identical(held.token, token)) {
        return;
      }
      _removeRetained(current, held);
      _resumePeerAfterRetained(current);
    };
  }

  /// Retained storage is separate from carrier envelope traffic. Refusal
  /// by any of the device, contact or peer layers still vetoes this file.
  /// Never change carriesBulk or advertise a file route for a chat client.
  bool _retainedAllowed(
    _InboundAttachmentState state,
    _RetainedOffer offer, {
    int index = 0,
  }) {
    final me = identity;
    final file = state.descriptor;
    final sender = _contactByDeviceId(state.peerDeviceId);
    if (_disposed ||
        _contactApprovalOwner == null ||
        _historyClosing ||
        !conestActive ||
        me == null ||
        !identical(offer.profile, _contactApprovalGeneration) ||
        !identical(_inboundAttachments[file.id], state) ||
        state.paused ||
        state.fromOwnDevice ||
        state.automaticAdmission ||
        state.finalizing ||
        state.recoverCheckpoint ||
        state.retryFinalCheckpoint ||
        state.debugTest != null ||
        state.blobs != null ||
        (state.received.isNotEmpty && !offer.resumable) ||
        index < 0 ||
        index >= offer.count ||
        !offer.permitted(me.deviceId, _now().millisecondsSinceEpoch) ||
        sender == null ||
        !_retainedContactAllowed(sender) ||
        sender.accountId != offer.sender.accountId ||
        sender.pairingRequestId != offer.sender.pairingRequestId ||
        sender.revivedAt != offer.sender.revivedAt ||
        !MessengerController._sameKeys(sender, offer.sender) ||
        !identical(
          _messageById(state.chatId, state.messageId),
          offer.message,
        )) {
      return false;
    }
    final account = switch (offer.kind) {
      TransportKind.deltaChat => _retainedEmailAccount,
      TransportKind.xmpp => _xmppChatClient,
      TransportKind.matrix => _matrixClient,
      _ => null,
    };
    return account != null &&
        offer.ownedBy(account, index) &&
        _retainedPolicyAllows(sender, offer.kind, file.sizeBytes);
  }

  void _refreshRetainedProvider(_InboundAttachmentState state) {
    final offer = state.retainedProvider;
    if (offer == null) return;
    final allowed = _retainedAllowed(state, offer);
    if (!identical(offer, state.retainedProvider)) return;
    if (!allowed ||
        (!state.sources.contains(offer.block) &&
            !state.sources.add(offer.block, preferred: true))) {
      _removeRetained(state, offer);
      return;
    }
    final slots = offer.count > 1 && _currentEnergyBudget.hedgedBlocks ? 2 : 1;
    // A selected packet or personal mailbox read covers every position,
    // including while verification is pending. Release the peer path on
    // any failed read. Independent per-piece providers may still hedge.
    final wholeCopy =
        offer.kind == TransportKind.matrix ||
        (offer is _SealedRetainedOffer &&
            (offer.access is XmppBlockRead || offer.personalMail));
    state.sources.retainWithin(
      slots,
      localCache: wholeCopy ? offer.block : null,
    );
  }

  void _removeRetained(_InboundAttachmentState state, _RetainedOffer offer) {
    if (!identical(state.retainedProvider, offer)) return;
    state.retireRetainedProvider();
  }

  /// Withdraw in the settings turn, before any save or restart. Waiting
  /// for the next provider callback would allow a quick off/on to revive a
  /// queued command or a source staged before the receiver chose to save.
  void _reviewRetainedPermissions({
    String? peerId,
    TransportKind? detached,
    bool matrixRefreshed = false,
  }) {
    // Relay blobs are deployed independently of retained-object trials.
    // Only device, contact and peer policy updates affect both paths.
    if (detached == null && !matrixRefreshed) {
      _reviewRelayPermissions(peerId: peerId);
    }
    if (!_vaultStore.enableProviderReservationTrial) return;
    _reviewMatrixCacheSelections(detached: detached);
    if (!matrixRefreshed &&
        (detached == null || detached == TransportKind.xmpp)) {
      _reviewXmppCopies(retire: detached == TransportKind.xmpp);
    }
    final target = peerId == null ? null : _contactByDeviceId(peerId);
    bool withdrawn(String id, TransportKind kind, int size) {
      if (peerId != null && id != peerId) return false;
      if (detached != null) return kind == detached;
      final peer = peerId == null ? _contactByDeviceId(id) : target;
      return peer == null ||
          !_retainedContactAllowed(peer) ||
          !_retainedPolicyAllows(peer, kind, size);
    }

    const mail = TransportKind.deltaChat;
    if (!matrixRefreshed && (detached == null || detached == mail)) {
      _reviewPersonalCopies(retire: detached == mail);
      final reading = RetainedEmailScheduler._verifying[this]?.state;
      if (reading != null &&
          withdrawn(reading.peerDeviceId, mail, reading.descriptor.sizeBytes)) {
        _cancelRetainedVerification(reading);
      }
      final selection = RetainedEmailScheduler._selected[this];
      if (selection != null &&
          withdrawn(selection._recipient, mail, selection._size)) {
        selection.cancel();
      }
      final channel = _emailChannel;
      final active = channel == null ? null : _submitting[channel];
      if (active != null &&
          withdrawn(active.peerDeviceId, mail, active.descriptor.sizeBytes)) {
        active.retainedSubmission?.cancel();
      }
      final cleanup = RetainedEmailCleanupController._cleaning[this];
      if (cleanup != null && withdrawn(cleanup._peerId, mail, cleanup._size)) {
        cleanup.cancel();
      }
    }

    // Only selected grants need contact checks. Finish collecting them
    // before cancelling any session that could invoke an owner callback.
    final retired = <(_InboundAttachmentState, _RetainedOffer)>[];
    for (final state in _inboundAttachments.values) {
      final offer = state.retainedProvider;
      if (offer == null) continue;
      if (matrixRefreshed) {
        // A token refresh may retain the same client session. A new
        // sign-in with the same account has a different incarnation.
        final client = _matrixClient;
        if (offer.kind == TransportKind.matrix &&
            (client == null || !offer.ownedBy(client, 0))) {
          retired.add((state, offer));
        }
      } else if (withdrawn(
        state.peerDeviceId,
        offer.kind,
        state.descriptor.sizeBytes,
      )) {
        retired.add((state, offer));
      }
    }
    for (final (state, offer) in retired) {
      if (!identical(offer, state.retainedProvider)) continue;
      final active = offer.hasReaders;
      _removeRetained(state, offer);
      if (active) {
        scheduleMicrotask(() => _resumePeerAfterRetained(state));
      }
    }
  }

  /// Profile replacement also retires staged grants awaiting a download
  /// decision. Pausing one file must leave every other source alone.
  void _retireRetainedProviders([_InboundAttachmentState? paused]) {
    if (!_vaultStore.enableProviderReservationTrial) return;
    _cancelMatrixCacheSelections(paused);
    _reviewXmppCopies(retire: paused == null, paused: paused);
    _reviewPersonalCopies(retire: paused == null, paused: paused);
    _cancelRetainedVerification(paused);
    if (paused != null) {
      final offer = paused.retainedProvider;
      if (offer != null) _removeRetained(paused, offer);
      return;
    }
    RetainedEmailScheduler._selected[this]?.cancel();
    final channel = _emailChannel;
    if (channel != null) _submitting[channel]?.retainedSubmission?.cancel();
    _retireRetainedCleanup();
    for (final state in _inboundAttachments.values.toList(growable: false)) {
      final offer = state.retainedProvider;
      if (offer != null) _removeRetained(state, offer);
    }
  }

  void _resumePeerAfterRetained(_InboundAttachmentState state) {
    if (_disposed ||
        _contactApprovalOwner == null ||
        _historyClosing ||
        !conestActive ||
        !identical(_inboundAttachments[state.descriptor.id], state) ||
        state.finalizing ||
        state.isComplete ||
        state.paused ||
        state.awaitingAcceptance ||
        !state.accepted) {
      return;
    }
    final peer = _contactByDeviceId(state.peerDeviceId);
    if (peer != null && _retainedContactAllowed(peer)) {
      _startInboundRequestWindow(state, peer);
    }
  }

  Future<void> _fetchRetainedBlock(
    _InboundAttachmentState state,
    BlockSource source,
    int index,
  ) async {
    final offer = state.retainedProvider;
    final lease = state.sources.claimProvider(index, source);
    if (lease == null) return;
    if (offer == null ||
        offer.block != source ||
        index < 0 ||
        index >= offer.count) {
      state.requestedInFlight.removeAll(state.sources.remove(source));
      return;
    }
    if (offer is _MatrixCacheOffer) {
      await _fetchMatrixCacheBlock(state, offer, source, index, lease);
      return;
    }
    final sealedOffer = offer as _SealedRetainedOffer;
    final piece = sealedOffer.pieces[index];
    final positions = sealedOffer.authenticatesPiece;
    // A replacement lease can begin before the cancelled read's finally
    // runs. Only this index is changing hands.
    sealedOffer.readers.remove(index)?.cancel();
    ProviderSession? reading;
    final id = state.descriptor.id;
    final session = _transferSessionById(id);
    final sender = _contactByDeviceId(state.peerDeviceId);

    bool attached() =>
        lease.current &&
        identical(state.retainedProvider, offer) &&
        identical(_inboundAttachments[id], state) &&
        state.requestedInFlight.contains(index) &&
        !state.received.contains(index);
    try {
      if (sender == null ||
          session == null ||
          !identical(session.attachment, state.descriptor) ||
          !attached() ||
          !_retainedAllowed(state, offer, index: index)) {
        return;
      }
      final message = offer.message;
      final binding = (
        sender: sender,
        message: identical(message.attachment, session.attachment)
            ? message
            : message.copyWith(attachment: session.attachment),
        transfer: session,
      );
      // Route announcements and local alias edits replace a contact row.
      // An approved mailbox read still pins both sides of the original
      // pairing, the exact advertised address and the selected account.
      // _retainedAllowed independently rechecks current keys and policies.
      ContactRecord? approvedSender() {
        final live = _contactByDeviceId(state.peerDeviceId);
        if (identical(sender, live)) return sender;
        if (!sealedOffer.personalMail ||
            live == null ||
            !sender.sameRecipientAs(live) ||
            !live.sameRecipientAs(sender) ||
            live.pairingRequestId != sender.pairingRequestId ||
            live.carrierAddress(offer.kind) !=
                sender.carrierAddress(offer.kind)) {
          return null;
        }
        return live;
      }

      DirectProviderTransfer? current(ProviderDescriptor descriptor) {
        if (!attached() ||
            !identical(piece.descriptor, descriptor) ||
            positions?.call(piece, state.descriptor.fileHashBase64) == false ||
            !state.accepted ||
            state.awaitingAcceptance ||
            state.partialPath == null ||
            approvedSender() == null ||
            !_retainedAllowed(state, offer, index: index) ||
            !attached()) {
          return null;
        }
        final latest = _transferSessionById(id);
        if (identical(session, latest)) return binding;
        if (positions == null || latest == null) return null;
        // Other verified blocks can publish an updated partial checkpoint
        // while this read is pending. Recheck that exact current row.
        return (sender: sender, message: binding.message, transfer: latest);
      }

      final reader = reading = sealedOffer.readers[index] =
          ProviderSession.retained(
            descriptor: piece.descriptor,
            source: piece.source,
            access: _DirectProviderAccess(
              sealedOffer.access,
              binding,
              current,
              position: positions == null ? null : index,
              renewing:
                  session.state == TransferState.reconnecting ||
                  (state.noFileRoute && session.state == TransferState.pending),
            ),
            nowMs: () => _now().millisecondsSinceEpoch,
          );
      final sealed = await lease.wait(reader.fetch());
      bool authorized() => attached() && reader.receipt != null && attached();
      final live = approvedSender();
      if (sealed == null || live == null || !authorized()) return;
      // The private receipt covers only the sealed object. The ordinary
      // block worker authenticates it against the original offer, then the
      // normal partial journal and whole-file verifier own completion.
      await _handleAttachmentChunkBytes(
        live,
        attachmentId: id,
        index: index,
        packedBytes: sealed,
        expectedHash: base64Decode(piece.plainHashBase64),
        via: source,
        providerCurrent: authorized,
      );
    } catch (error) {
      if (attached()) {
        appendDebugLog('Provider read failed: ${error.runtimeType}');
      }
    } finally {
      if (identical(state.retainedProvider, offer) &&
          identical(sealedOffer.readers[index], reading)) {
        sealedOffer.readers.remove(index);
        reading?.cancel();
        final failed = attached();
        if (failed) {
          // failed() retires this lease before remove() can report the
          // orphan. Free the inbound slot now unless a peer hedge owns it.
          state.sources.failed(index, source);
          if (!state.sources.hasRequest(index)) {
            state.requestedInFlight.remove(index);
          }
        }
        if (failed ||
            positions == null ||
            state.isComplete ||
            state.sources.wasDropped(source)) {
          _removeRetained(state, offer);
          _resumePeerAfterRetained(state);
        }
      }
    }
  }
}
