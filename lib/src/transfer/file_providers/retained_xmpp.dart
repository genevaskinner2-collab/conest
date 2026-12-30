part of '../../messenger_controller.dart';

/// One confirmation for one already active direct file. A later discovery,
/// account change or pause requires a new review. Never expose a slot URL.
final class RetainedXmppReview implements RetainedSubmission {
  RetainedXmppReview._({
    required this.outbound,
    required this.fileName,
    required this.account,
    required this.service,
    required bool Function() current,
    required Future<bool> Function() submit,
    required void Function() release,
  }) : _current = current,
       _submit = submit,
       _release = release;

  final bool outbound;
  final String fileName;
  final String account;
  final String service;
  final bool Function() _current;
  final Future<bool> Function() _submit;
  final void Function() _release;
  final _stop = Completer<void>();
  bool _started = false;
  XmppSlotRequest? _request;
  HolderTurn? _turn;
  void Function()? _withdraw;

  bool get available => !_started && !_stop.isCompleted && _current();

  @override
  void cancel() {
    if (_stop.isCompleted) return;
    _stop.complete();
    _request?.cancel();
    _turn?.cancel();
    _withdraw?.call();
    _withdraw = null;
    _release();
  }

  Future<bool> confirm() async {
    if (!available) return false;
    _started = true;
    try {
      return await Future.any([_submit(), _stop.future.then((_) => false)]);
    } catch (_) {
      // Transport failures can contain slot credentials or account details.
      return false;
    } finally {
      cancel();
    }
  }
}

/// An unaccepted GET reference. The transfer journal never holds the URL.
final class _XmppCopyNotice {
  _XmppCopyNotice(
    this.state,
    this.source,
    this.descriptor,
    this.current,
    this.packed,
  );
  final _InboundAttachmentState state;
  final RetainedProviderSource source;
  final ProviderDescriptor descriptor;
  final XmppBlockRead? packed;
  final bool Function() current;
  late final Timer expires;

  bool get available =>
      state.awaitingAcceptance &&
      !state.accepted &&
      state.retainedProvider == null &&
      current();
}

extension RetainedXmppCopies on MessengerController {
  static const _kind = TransportKind.xmpp;
  static const _lifetime = Duration(
    milliseconds: ProviderCoordinator.xmppLifetimeMs,
  );
  static const _object = 'block0';
  static final _reviews = Expando<RetainedXmppReview>();
  static final _notices = Expando<Map<String, _XmppCopyNotice>>();
  static final _attempted = Expando<bool>();
  static final _activePack = Expando<XmppBlockRead>();

  /// Retire the HTTP request in the same turn as a connection loss. A
  /// successful stream resume can keep ordinary chats connected to the
  /// same JID, but must never revive an earlier file decision.
  void _xmppTransferStatusChanged(Object owner) {
    if (_disposed) return;
    if (_vaultStore.enableProviderReservationTrial) {
      final channel = _xmppChannel;
      final chat = _xmppChatClient;
      if ((identical(owner, channel) &&
              channel?.state != XmppCarrierState.connected) ||
          (identical(owner, chat?.session) && chat?.connected != true)) {
        _reviewRetainedPermissions(detached: TransportKind.xmpp);
      }
    }
    notifyListeners();
  }

  /// Both directions use the already selected chat resource. The carrier
  /// instance owns the shared account budget. A separate chat login is
  /// never silently enrolled for transfers.
  bool _xmppCopyAccount(XmppSlotOwner owner) {
    final chat = _xmppChatClient;
    final channel = _xmppChannel;
    return _vaultStore.enableProviderReservationTrial &&
        !_disposed &&
        _contactApprovalOwner != null &&
        !_historyClosing &&
        _blobUploadAllowed &&
        _xmppChatsAllowed &&
        _carrierAllowed(_kind) &&
        channel != null &&
        channel.state == XmppCarrierState.connected &&
        channel.config.jid == owner.jid &&
        _carrierSessionCurrent(channel) &&
        chat != null &&
        owner.ownedBy(chat);
  }

  int _xmppSealedLength(
    AttachmentDescriptor file,
    XmppSlotOwner owner, {
    int occupied = 0,
    int remainingMs = ProviderCoordinator.xmppLifetimeMs,
  }) {
    if (file.protocolVersion != 2 || file.chunkHashes.isNotEmpty) return 0;
    return ProviderCoordinator.xmppBytes(
      file.sizeBytes,
      file.chunkSize,
      file.chunkCount,
      advertisedLimit: owner.limit,
      occupied: occupied,
      remainingMs: remainingMs,
    );
  }

  /// The notice, review and submission have separate lifetimes. Detaching
  /// a mailbox or Matrix client does not retire this account's command.
  void _reviewXmppCopies({
    bool retire = false,
    _InboundAttachmentState? paused,
  }) {
    final notices = _notices[this];
    notices?.removeWhere((_, notice) {
      if (!retire && !identical(paused, notice.state) && notice.available) {
        return false;
      }
      notice.expires.cancel();
      return true;
    });
    final review = _reviews[this];
    if (review != null && (retire || !review._current())) review.cancel();
  }

  XmppSlotOwner? _xmppCopyOwner() {
    final chat = _xmppChatClient;
    if (chat == null) return null;
    final owner = XmppSlotOwner.pin(chat);
    if (owner == null || owner.origin == null || !_xmppCopyAccount(owner)) {
      return null;
    }
    return owner;
  }

  bool _canOfferXmpp(
    _OutboundAttachmentState state,
    XmppSlotOwner owner, {
    RetainedXmppReview? review,
  }) {
    final file = state.descriptor;
    final peer = _contactByDeviceId(state.peerDeviceId);
    final message = _messageById(state.peerDeviceId, state.messageId);
    return identical(state, _outboundAttachments[file.id]) &&
        (review != null || _attempted[state] != true) &&
        identical(state.retainedSubmission, review) &&
        state.retainedTrial == null &&
        !state.paused &&
        !state.peerVerifying &&
        !state.servesOwnDevice &&
        !state.lanOnly &&
        !state.requiresLan &&
        !state.relayCopyAnnounced &&
        !_outboundDebugAttachmentTests.containsKey(file.id) &&
        _isActiveOutbound(state.peerDeviceId, file.id) &&
        (file.chunkCount == 1 ||
            (state.sourceKind == TransferSourceKind.privateSpool &&
                !state.promoted &&
                p.isAbsolute(state.sourcePath))) &&
        _xmppSealedLength(file, owner) > 0 &&
        peer != null &&
        !peer.ownDevice &&
        _retainedContactAllowed(peer) &&
        _attachmentRecipientCurrent(state.recipient) &&
        _retainedPolicyAllows(peer, _kind, file.sizeBytes) &&
        message != null &&
        message.outbound &&
        !message.deleted &&
        !message.untrusted &&
        message.attachment?.id == file.id &&
        (message.state == DeliveryState.relayed ||
            message.state == DeliveryState.local);
  }

  bool canReviewXmppCopy(String id) {
    if (!_vaultStore.enableProviderReservationTrial || _reviews[this] != null) {
      return false;
    }
    final notice = _notices[this]?[id];
    if (notice != null) {
      return notice.available &&
          (notice.packed == null || _activePack[this] == null);
    }
    final state = _outboundAttachments[id];
    if (state == null || _attempted[state] == true) return false;
    final owner = _xmppCopyOwner();
    return owner != null && _canOfferXmpp(state, owner);
  }

  RetainedXmppReview? reviewXmppCopy(String id) {
    if (!canReviewXmppCopy(id)) return null;
    final owner = _xmppCopyOwner();
    if (owner == null) return null;
    final notice = _notices[this]?[id];
    final outbound = notice == null ? _outboundAttachments[id] : null;
    if (notice == null && outbound == null) return null;
    final profile = _contactApprovalGeneration;
    final network = _blockNetwork;
    final channel = _xmppChannel;
    final pauseTurn = outbound?.pauseTurn;
    final peerPauseTurn = outbound?.peerPauseTurn;
    late final RetainedXmppReview review;
    bool current() =>
        identical(review, _reviews[this]) &&
        !review._stop.isCompleted &&
        identical(profile, _contactApprovalGeneration) &&
        identical(network, _blockNetwork) &&
        identical(channel, _xmppChannel) &&
        _xmppCopyAccount(owner) &&
        (notice != null
            ? review._withdraw != null
                  ? notice.current()
                  : identical(notice, _notices[this]?[id]) && notice.available
            : outbound!.pauseTurn == pauseTurn &&
                  outbound.peerPauseTurn == peerPauseTurn &&
                  _canOfferXmpp(outbound, owner, review: review));
    review = RetainedXmppReview._(
      outbound: notice == null,
      fileName: (notice?.state.descriptor ?? outbound!.descriptor).fileName,
      account: owner.jid,
      service: owner.service,
      current: current,
      submit: () => notice == null
          ? _submitXmppCopy(outbound!, owner, review, current)
          : _acceptXmppCopy(notice, review, current),
      release: () {
        if (identical(_reviews[this], review)) _reviews[this] = null;
        if (outbound != null &&
            identical(outbound.retainedSubmission, review)) {
          outbound.retainedSubmission = null;
        }
        _scheduleTransferVisualUpdate();
      },
    );
    _reviews[this] = review;
    outbound?.retainedSubmission = review;
    return review;
  }

  Future<({Uint8List bytes, String digest, List<List<Object>>? hashes})?>
  _prepareXmppCopy(
    _OutboundAttachmentState state,
    bool Function() current,
  ) async {
    final file = state.descriptor;
    if (file.chunkCount == 1) {
      final prepared = await _prepareRetainedBlock(state);
      if (prepared == null) return null;
      return (
        bytes: prepared.block.ciphertext,
        digest: prepared.digest,
        hashes: null,
      );
    }
    // The local file must still match the whole-file hash in the offer.
    // Never open a newly selected path or grant access to another file.
    final source = await VerifiedCacheFile.open(
      file: File(state.sourcePath),
      size: file.sizeBytes,
      block: file.chunkSize,
      expectedHash: base64Decode(file.fileHashBase64),
      worker: _attachmentBlockWorker,
      allowed: current,
    );
    if (source == null) return null;
    try {
      return await XmppBlocks.prepare(
        file: source,
        worker: _attachmentBlockWorker,
        key: base64Decode(file.encryptionKeyBase64),
        header: state.blockHeader,
      );
    } finally {
      await source.close();
    }
  }

  Future<bool> _submitXmppCopy(
    _OutboundAttachmentState state,
    XmppSlotOwner owner,
    RetainedXmppReview review,
    bool Function() current,
  ) async {
    final me = identity;
    if (me == null || !current()) return false;
    final file = state.descriptor;
    final claims = _vaultStore.xmppProviderReservationsFor(
      me,
      owner.jid,
      owner.resource,
    );
    final window = ProviderDeadline.start(
      nowMs: () => _now().millisecondsSinceEpoch,
      sealedBytes: _xmppSealedLength(file, owner),
      expiresAtMs: _now().add(_lifetime).millisecondsSinceEpoch,
    );
    if (claims == null || window == null) return false;
    bool authorized() => current() && window.current;
    final deadline = window.arm(review.cancel);
    unawaited(review._stop.future.then((_) => deadline.cancel()));
    final prepared = await _prepareXmppCopy(state, authorized);
    if (prepared == null || !authorized()) return false;
    final (:bytes, :digest, :hashes) = prepared;
    final descriptor = ProviderDescriptor(
      providerId: 'xmpp',
      transferId: file.id,
      objectId: hashes == null ? _object : XmppBlocks.object,
      recipientId: state.peerDeviceId,
      length: bytes.length,
      digest: digest,
      expiresAtMs: _now().add(_lifetime).millisecondsSinceEpoch,
    );
    final bound = _retainedDirect(state.messageId, descriptor, _kind);
    if (bound == null ||
        bound.mailbox != owner.jid ||
        (!identical(bound.message.attachment, file) &&
            jsonEncode(bound.message.attachment!.toJson()) !=
                jsonEncode(file.toJson()))) {
      return false;
    }
    bool permitted() =>
        authorized() &&
        claims.currentXmpp(owner.jid, owner.resource) &&
        _retainedDirect(state.messageId, descriptor, _kind)?.scope ==
            bound.scope;

    if (!permitted()) return false;
    var status = await claims.inspect(descriptor, scope: bound.scope);
    if (!permitted()) return false;
    if (status == null) {
      // Enrollment is restricted to the first open of a fresh trial profile.
      // Never recreate missing evidence on an existing account or restore.
      if (!await _vaultStore.initializeProviderReservations() || !permitted()) {
        return false;
      }
      status = await claims.inspect(descriptor, scope: bound.scope);
    }
    if (!permitted() || status == null) return false;
    if (status != ProviderClaimState.available) {
      // Reopening reconstructs the file state. Once the durable read has
      // confirmed an earlier attempt, do not offer repeated dead commands.
      _attempted[state] = true;
      return false;
    }
    final turn = review._turn = _privateCarrierTurn(_kind, permitted);
    if (turn == null) return false;
    final origin = owner.origin!;
    final request = review._request = XmppSlotRequest.vault(
      descriptor: descriptor,
      reservations: claims,
      owner: owner,
      transferScope: bound.scope,
      access: _RetainedCopyAccess(descriptor, () => turn.current),
      nowMs: () => _now().millisecondsSinceEpoch,
      allowsOrigin: (candidate) => origin == candidate,
    );
    final slot = await turn.withAccountTurn((check) {
      check();
      _attempted[state] = true;
      return request.submit(bytes);
    });
    if (slot == null || !permitted()) return false;
    return _announceXmppCopy(state, descriptor, slot, permitted, hashes);
  }

  Future<bool> _announceXmppCopy(
    _OutboundAttachmentState state,
    ProviderDescriptor descriptor,
    Uri slot,
    bool Function() permitted,
    List<List<Object>>? hashes,
  ) async {
    final me = _requireIdentity();
    final peer = _contactByDeviceId(state.peerDeviceId);
    if (peer == null || !permitted()) return false;
    // Keep the entire private reference inside the existing authenticated
    // attachment control channel. There is deliberately no top-level
    // attachmentId or relay grant for an older reader to interpret.
    final envelope = await _crypto.encryptPayloadEnvelope(
      kind: 'attachment_blobs',
      messageId: _randomId('ablob'),
      conversationId: _crypto.conversationIdFor(peer.deviceId),
      senderAccountId: me.accountId,
      senderDeviceId: me.deviceId,
      recipientDeviceId: peer.deviceId,
      contact: peer,
      plaintext: jsonEncode({
        (hashes == null ? 'retainedXmppV1' : 'retainedXmppV2'): {
          'transfer': descriptor.transferId,
          'object': descriptor.objectId,
          'message': state.messageId,
          'recipient': descriptor.recipientId,
          'length': descriptor.length,
          'digest': descriptor.digest,
          'expiresAtMs': descriptor.expiresAtMs,
          'url': slot.toString(),
          'pieces': ?hashes,
        },
      }),
    );
    if (!permitted()) return false;
    await _deliverToContact(
      contact: peer,
      recipientDeviceId: peer.deviceId,
      envelope: envelope,
      beforeHandoff: () {
        if (!permitted()) {
          throw const TransportSendCancelled('File copy retired.');
        }
      },
    );
    return permitted();
  }

  /// Only called from the authenticated attachment dispatcher. Neither a
  /// persisted message nor an untrusted public URL can create a notice.
  void _stageRetainedXmpp(
    ContactRecord sender,
    Map<String, dynamic> data, {
    bool packed = false,
  }) {
    if (data.length != (packed ? 9 : 8) ||
        data['object'] != (packed ? XmppBlocks.object : _object) ||
        data['transfer'] is! String ||
        data['message'] is! String ||
        data['recipient'] is! String ||
        data['length'] is! int ||
        data['digest'] is! String ||
        data['expiresAtMs'] is! int ||
        data['url'] is! String) {
      return;
    }
    final id = data['transfer'] as String;
    final state = _inboundAttachments[id];
    final owner = _xmppCopyOwner();
    final url = data['url'] as String;
    final currentPeer = _contactByDeviceId(sender.deviceId);
    if (state == null ||
        owner == null ||
        !state.awaitingAcceptance ||
        state.accepted ||
        state.retainedProvider != null ||
        _acceptingIncomingAttachmentIds.contains(id) ||
        sender.ownDevice ||
        !_retainedContactAllowed(sender) ||
        currentPeer == null ||
        !sender.sameRecipientAs(currentPeer) ||
        data['message'] != state.messageId ||
        data['recipient'] != identity?.deviceId ||
        state.peerDeviceId != sender.deviceId ||
        state.fromOwnDevice ||
        state.automaticAdmission ||
        state.debugTest != null ||
        packed != (state.descriptor.chunkCount > 1) ||
        url.length > 8192 ||
        url.contains(RegExp(r'[\x00-\x20\x7f]'))) {
      return;
    }
    final slot = Uri.tryParse(url);
    if (slot == null ||
        slot.scheme != 'https' ||
        slot.host.isEmpty ||
        slot.hasFragment ||
        slot.userInfo.isNotEmpty ||
        slot.origin != owner.origin ||
        slot.toString() != url) {
      return;
    }
    final ProviderDescriptor descriptor;
    try {
      descriptor = ProviderDescriptor(
        providerId: 'xmpp',
        transferId: id,
        objectId: packed ? XmppBlocks.object : _object,
        recipientId: data['recipient'] as String,
        length: data['length'] as int,
        digest: data['digest'] as String,
        expiresAtMs: data['expiresAtMs'] as int,
      );
    } on FormatException {
      return;
    }
    final profile = _contactApprovalGeneration;
    final channel = _xmppChannel;
    final network = _blockNetwork;
    final pairing = _transferRecipientBinding(currentPeer);
    final message = _messageById(sender.deviceId, state.messageId);
    if (message == null ||
        message.deleted ||
        message.untrusted ||
        message.outbound ||
        message.state != DeliveryState.pending ||
        message.recipientDeviceId != descriptor.recipientId ||
        message.senderDeviceId != sender.deviceId ||
        message.attachment?.id != id) {
      return;
    }
    // Drop duplicate notices and enforce the per-profile cap before
    // decoding a hash list or allocating per-position sessions.
    final notices = _notices[this] ??= {};
    if (notices[id]?.available == true) return;
    _reviewXmppCopies();
    final opened = _now().millisecondsSinceEpoch;
    final remaining = descriptor.expiresAtMs - opened;
    if (notices.containsKey(id) ||
        descriptor.length !=
            _xmppSealedLength(
              state.descriptor,
              owner,
              occupied: notices.length,
              remainingMs: remaining,
            )) {
      return;
    }

    // Keep the receiver's first observation through review and all reads.
    // Restoring an earlier wall time cannot revive an expired selection.
    int? observed = opened;
    bool current() {
      final previous = observed;
      if (previous == null) return false;
      final now = _now().millisecondsSinceEpoch;
      if (ProviderCoordinator.advanceRead(
            ProviderReadPhase.reading,
            ProviderReadEvent.check,
            observedMs: previous,
            nowMs: now,
            deadlineMs: descriptor.expiresAtMs,
          ) ==
          null) {
        observed = null;
        return false;
      }
      observed = now;
      final peer = _contactByDeviceId(sender.deviceId);
      return identical(profile, _contactApprovalGeneration) &&
          identical(channel, _xmppChannel) &&
          identical(network, _blockNetwork) &&
          identical(state, _inboundAttachments[id]) &&
          identical(message, _messageById(sender.deviceId, state.messageId)) &&
          identity?.deviceId == descriptor.recipientId &&
          !state.paused &&
          !state.finalizing &&
          !state.isComplete &&
          state.blobs == null &&
          _xmppCopyAccount(owner) &&
          peer != null &&
          _retainedContactAllowed(peer) &&
          (identical(peer, currentPeer) ||
              _transferRecipientBinding(peer) == pairing) &&
          _retainedPolicyAllows(peer, _kind, state.descriptor.sizeBytes);
    }

    final source = RetainedProviderSource.xmpp(
      owner: owner,
      slot: slot,
      authenticatesSlot: (url, object) =>
          identical(url, slot) && identical(object, descriptor) && current(),
      newClient: HttpClient.new,
      pace: (issue, cancelled) async {
        final turn = _privateCarrierTurn(_kind, current);
        if (turn == null) return null;
        unawaited(cancelled.then((_) => turn.cancel()));
        return turn.withAccountTurn((check) {
          check();
          return issue();
        });
      },
    );
    final file = state.descriptor;
    final blocks = packed
        ? XmppBlockRead.bind(
            descriptor: descriptor,
            source: source,
            access: _RetainedCopyAccess(descriptor, current),
            fileHash: file.fileHashBase64,
            size: file.sizeBytes,
            block: file.chunkSize,
            count: file.chunkCount,
            hashes: data['pieces'],
            nowMs: () => _now().millisecondsSinceEpoch,
          )
        : null;
    if (packed && blocks == null) return;
    final notice = _XmppCopyNotice(state, source, descriptor, current, blocks);
    if (!notice.available) return;
    notices[id] = notice;
    notice.expires = Timer(Duration(milliseconds: remaining), () {
      if (identical(notices[id], notice)) {
        notices.remove(id);
        _reviewXmppCopies();
        if (!_disposed) notifyListeners();
      }
    });
    notifyListeners();
  }

  Future<bool> _acceptXmppCopy(
    _XmppCopyNotice notice,
    RetainedXmppReview review,
    bool Function() current,
  ) async {
    final state = notice.state;
    final id = state.descriptor.id;
    if (!current() || _acceptingIncomingAttachmentIds.contains(id)) {
      return false;
    }
    final blocks = notice.packed;
    if (blocks != null && _activePack[this] != null) return false;
    Timer? expiry;
    final revoke = blocks == null
        ? offerRetainedProvider(
            senderDeviceId: state.peerDeviceId,
            messageId: state.messageId,
            descriptor: notice.descriptor,
            source: notice.source,
            access: _RetainedCopyAccess(notice.descriptor, notice.current),
          )
        : _offerRetainedPieces(
            senderDeviceId: state.peerDeviceId,
            messageId: state.messageId,
            pieces: blocks.pieces,
            access: blocks,
            authenticatesPiece: blocks.authenticatesPosition,
            release: () {
              expiry?.cancel();
              if (identical(_activePack[this], blocks)) {
                _activePack[this] = null;
                if (!_disposed) _scheduleTransferVisualUpdate();
              }
              blocks.cancel();
            },
          );
    if (revoke == null) return false;
    if (blocks != null) {
      // One in-memory packed object per controller, regardless of how
      // many notices have arrived. Pausing closes it through offer.cancel.
      _activePack[this] = blocks;
      expiry = Timer(
        Duration(
          milliseconds:
              notice.descriptor.expiresAtMs - _now().millisecondsSinceEpoch,
        ),
        revoke,
      );
    }
    review._withdraw = revoke;
    _notices[this]?.remove(id);
    notice.expires.cancel();
    // Dismissal during space allocation must release this grant. Once
    // accepted, ordinary controls own cancellation and peer fallback.
    try {
      await acceptIncomingAttachment(id);
      if (state.accepted &&
          !state.awaitingAcceptance &&
          !review._stop.isCompleted) {
        review._withdraw = null;
        return true;
      }
    } finally {
      review._withdraw?.call();
      review._withdraw = null;
    }
    return false;
  }
}
