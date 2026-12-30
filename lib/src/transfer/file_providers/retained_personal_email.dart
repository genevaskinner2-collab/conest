part of '../../messenger_controller.dart';

enum RetainedEmailAction { request, send, download }

/// One local decision. The request, the actual SMTP handoff and a subsequent
/// IMAP read each need a separate choice on the appropriate device.
final class RetainedEmailReview implements RetainedSubmission {
  RetainedEmailReview._(
    this.action,
    this._copy,
    this._current,
    this._submit,
    this._release,
  );
  final RetainedEmailAction action;
  final _MailCopyRequest _copy;
  final bool Function() _current;
  final Future<bool> Function() _submit;
  final void Function() _release;
  final _stop = Completer<void>();
  bool _started = false;
  HolderTurn? _turn;
  ProviderSubmission? _submission;
  void Function()? _withdraw;

  String get fileName => _copy.file.fileName;
  String get account => _copy.channel.config.mail;
  String get otherMailbox => _copy.otherMailbox;
  bool get available => !_started && !_stop.isCompleted && _current();

  @override
  void cancel() {
    if (_stop.isCompleted) return;
    _stop.complete();
    _turn?.cancel();
    _submission?.cancel();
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
      // SMTP and IMAP errors can contain private account information.
      return false;
    } finally {
      cancel();
    }
  }
}

/// Ephemeral direct control, distinct from the ordinary attachment offer.
/// Only this controller owns the request. A restart cannot infer consent.
final class _MailCopyRequest {
  _MailCopyRequest({
    required this.inbound,
    required this.outbound,
    required this.channel,
    required this.peer,
    required this.otherMailbox,
    required this.token,
    required this.expiresAt,
    required this.binding,
    required this.recipient,
    required this.current,
  });
  final _InboundAttachmentState? inbound;
  final _OutboundAttachmentState? outbound;
  final EmailCarrierChannel channel;
  final ContactRecord peer;
  final String otherMailbox;
  final String token;
  final int expiresAt;
  final String binding;
  final String recipient;
  final bool Function() current;
  AttachmentDescriptor get file => inbound?.descriptor ?? outbound!.descriptor;
  String get message => inbound?.messageId ?? outbound!.messageId;
  SignedRetainedEmail? notice;
  Timer? expiry;
  void Function()? withdraw;
  bool reading = false;

  Map<String, Object> control([SignedRetainedEmail? ready]) => {
    'phase': ready == null ? 'request' : 'ready',
    'request': token,
    'transfer': file.id,
    'message': message,
    'recipient': recipient,
    'binding': binding,
    'expiresAtMs': expiresAt,
    if (ready != null) ...{
      'object': ready.descriptor.objectId,
      'length': ready.descriptor.length,
      'digest': ready.descriptor.digest,
      'signature': ready.signatureBase64,
    },
  };
}

/// Claim the same account limiter as normal mail once, when the block
/// scheduler actually selects IMAP. A declined file does not use a turn.
final class _PacedPersonalRead implements ObjectImap {
  _PacedPersonalRead(this.owner, this.turn);
  final PersonalMailObject owner;
  final HolderTurn turn;
  @override
  Object get incarnation => owner.incarnation;
  @override
  Object get selection => owner.selection;
  @override
  bool permits(ProviderDescriptor descriptor) => owner.permits(descriptor);

  @override
  Future<Uint8List?> peek(
    int maxBytes,
    Future<void> cancelled, {
    required bool Function() authorize,
  }) {
    unawaited(cancelled.then((_) => turn.cancel()));
    return turn.withAccountTurn((check) {
      check();
      return owner.peek(
        maxBytes,
        cancelled,
        authorize: () {
          check();
          if (!authorize()) return false;
          check();
          return true;
        },
      );
    });
  }

  @override
  Future<Uint8List?> decode(
    Uint8List message,
    int maxBytes,
    Future<void> cancelled,
  ) => owner.decode(message, maxBytes, cancelled);
}

extension RetainedPersonalEmail on MessengerController {
  static const _kind = TransportKind.deltaChat;
  static const _lifetimeMs = 15 * 60 * 1000;
  static final _pending = Expando<Map<String, _MailCopyRequest>>();
  static final _review = Expando<RetainedEmailReview>();
  static final _attempted = Expando<bool>();

  bool _mailFile(AttachmentDescriptor file) =>
      file.protocolVersion == 2 &&
      file.chunkHashes.isEmpty &&
      file.chunkCount == 1 &&
      file.chunkSize == MessengerController._attachmentChunkSize &&
      file.sizeBytes > 0 &&
      file.sizeBytes <= file.chunkSize;

  bool _mayRequestMail(_InboundAttachmentState state) =>
      state.awaitingAcceptance &&
      !state.accepted &&
      !_acceptingIncomingAttachmentIds.contains(state.descriptor.id) &&
      !state.paused &&
      !state.fromOwnDevice &&
      !state.automaticAdmission &&
      state.debugTest == null &&
      state.retainedProvider == null &&
      state.blobs == null &&
      _mailFile(state.descriptor);

  bool _maySendMail(_OutboundAttachmentState state) =>
      !state.paused &&
      !state.peerVerifying &&
      !state.servesOwnDevice &&
      !state.lanOnly &&
      !state.requiresLan &&
      !state.relayCopyAnnounced &&
      state.retainedTrial == null &&
      !_outboundDebugAttachmentTests.containsKey(state.descriptor.id) &&
      _isActiveOutbound(state.peerDeviceId, state.descriptor.id) &&
      _attachmentRecipientCurrent(state.recipient) &&
      _mailFile(state.descriptor);

  bool _mailSelection(
    EmailCarrierChannel channel,
    ContactRecord peer,
    int size,
  ) =>
      _vaultStore.enableProviderReservationTrial &&
      !_disposed &&
      !_historyClosing &&
      _contactApprovalOwner != null &&
      _blobUploadAllowed &&
      _carrierAllowed(_kind) &&
      channel.personalMailSelection != null &&
      identical(_retainedEmailAccount, channel) &&
      !peer.ownDevice &&
      _retainedContactAllowed(peer) &&
      _retainedPolicyAllows(peer, _kind, size);

  _MailCopyRequest? _bindMailRequest({
    _InboundAttachmentState? inbound,
    _OutboundAttachmentState? outbound,
    required String token,
    required int expiresAt,
  }) {
    final me = identity;
    final channel = _retainedEmailAccount;
    final file = inbound?.descriptor ?? outbound!.descriptor;
    final message = inbound?.messageId ?? outbound!.messageId;
    final peerId = inbound?.peerDeviceId ?? outbound!.peerDeviceId;
    final peer = _contactByDeviceId(peerId);
    final row = _messageById(peerId, message);
    final start = _now().millisecondsSinceEpoch;
    if (me == null ||
        channel == null ||
        peer == null ||
        !_mailSelection(channel, peer, file.sizeBytes) ||
        !MailCopyMessage.validObject(token) ||
        expiresAt <= start ||
        expiresAt - start > _lifetimeMs ||
        row == null ||
        row.deleted ||
        row.untrusted ||
        row.groupFile != null ||
        row.outbound != (outbound != null) ||
        row.attachment?.id != file.id ||
        row.senderDeviceId != (inbound != null ? peerId : me.deviceId) ||
        row.recipientDeviceId != (inbound != null ? me.deviceId : peerId) ||
        (inbound != null
            ? !_mayRequestMail(inbound) || row.state != DeliveryState.pending
            : !_maySendMail(outbound!) ||
                  outbound.retainedSubmission != null ||
                  _attempted[outbound] == true ||
                  !row.state.awaitsRecipientAck)) {
      return null;
    }
    final address = peer.carrierAddress(_kind);
    final other = EmailAddress.tryParse(address ?? '');
    if (other == null ||
        other.encode() != address ||
        other.mail == channel.config.mail) {
      return null;
    }
    final profile = _contactApprovalGeneration;
    final network = _blockNetwork;
    final selection = channel.personalMailSelection;
    final local = channel.localAddress;
    final pairing = _transferRecipientBinding(peer);
    final pause = inbound?.pauseTurn ?? outbound!.pauseTurn;
    final peerPause = outbound?.peerPauseTurn;
    late final _MailCopyRequest request;
    bool current() {
      final live = _contactByDeviceId(peerId);
      final now = _now().millisecondsSinceEpoch;
      if (now < start ||
          now >= expiresAt ||
          !identical(profile, _contactApprovalGeneration) ||
          !identical(network, _blockNetwork) ||
          !identical(selection, channel.personalMailSelection) ||
          channel.localAddress != local ||
          live == null ||
          !_mailSelection(channel, live, file.sizeBytes) ||
          live.carrierAddress(_kind) != address ||
          (!identical(live, peer) &&
              _transferRecipientBinding(live) != pairing)) {
        return false;
      }
      if (inbound != null) {
        return identical(_inboundAttachments[file.id], inbound) &&
            identical(_messageById(peerId, message), row) &&
            inbound.pauseTurn == pause &&
            !inbound.paused &&
            !inbound.finalizing &&
            inbound.blobs == null &&
            (request.reading || _mayRequestMail(inbound));
      }
      return identical(_outboundAttachments[file.id], outbound) &&
          outbound!.pauseTurn == pause &&
          outbound.peerPauseTurn == peerPause &&
          _maySendMail(outbound) &&
          _messageById(peerId, message)?.state.awaitsRecipientAck == true;
    }

    return request = _MailCopyRequest(
      inbound: inbound,
      outbound: outbound,
      channel: channel,
      peer: peer,
      otherMailbox: other.mail,
      token: token,
      expiresAt: expiresAt,
      recipient: inbound != null ? me.deviceId : peerId,
      binding: _historyStamp([
        'retained-personal-mail-v1',
        row.senderDeviceId,
        row.recipientDeviceId,
        outbound != null ? local : address,
        outbound != null ? address : local,
        message,
        file.toJson(),
      ]),
      current: current,
    );
  }

  bool _ownsMailCopy(_MailCopyRequest copy) =>
      identical(_pending[this]?[copy.file.id], copy) && copy.current();

  // The vault's durable reservation is per account, transfer, object and
  // recipient. A fresh request token or expiry must never select a new
  // object after an ambiguous SMTP reply. Both peers can check this opaque
  // Message-ID using the original encrypted offer, before any inbox access.
  String _mailCopyObject(_MailCopyRequest copy) => _historyStamp([
    'retained-personal-mail-object-v1',
    copy.outbound == null ? copy.otherMailbox : copy.channel.config.mail,
    copy.message,
    copy.file.id,
    copy.file.noncePrefixBase64,
  ]).substring(0, 32);

  void _forgetMailCopy(_MailCopyRequest copy, {bool release = true}) {
    final id = copy.file.id;
    if (!identical(_pending[this]?[id], copy)) return;
    _pending[this]!.remove(id);
    copy.expiry?.cancel();
    final withdraw = copy.withdraw;
    copy.withdraw = null;
    if (release) withdraw?.call();
  }

  void _reviewPersonalCopies({
    bool retire = false,
    _InboundAttachmentState? paused,
  }) {
    final pending = _pending[this];
    if (pending != null) {
      for (final copy in pending.values.toList(growable: false)) {
        if (retire ||
            (paused != null && identical(paused, copy.inbound)) ||
            !copy.current()) {
          _forgetMailCopy(copy);
        }
      }
    }
    final review = _review[this];
    if (review != null &&
        (retire ||
            (paused != null && identical(paused, review._copy.inbound)) ||
            !review._current())) {
      review.cancel();
    }
  }

  bool _retainMailCopy(_MailCopyRequest copy) {
    final pending = _pending[this] ??= {};
    if (pending.length >= 16 ||
        pending.containsKey(copy.file.id) ||
        !copy.current()) {
      return false;
    }
    pending[copy.file.id] = copy;
    copy.expiry = Timer(
      Duration(milliseconds: copy.expiresAt - _now().millisecondsSinceEpoch),
      () {
        _forgetMailCopy(copy);
        final review = _review[this];
        if (identical(review?._copy, copy)) review?.cancel();
        if (!_disposed) notifyListeners();
      },
    );
    return true;
  }

  /// Only the authenticated direct-file dispatcher can introduce a request
  /// or a response. Neither carrying a normal envelope nor reading an inbox
  /// can create an attachment or authorize a retained transfer.
  void _stagePersonalCopy(ContactRecord sender, Map<String, dynamic> data) {
    if (!_vaultStore.enableProviderReservationTrial || sender.ownDevice) return;
    final id = data['transfer'];
    final token = data['request'];
    final deadline = data['expiresAtMs'];
    final phase = data['phase'];
    final live = _contactByDeviceId(sender.deviceId);
    if (id is! String ||
        id.isEmpty ||
        id.length > 128 ||
        token is! String ||
        !MailCopyMessage.validObject(token) ||
        deadline is! int ||
        deadline <= 0 ||
        deadline > 9007199254740991 ||
        live == null ||
        !sender.sameRecipientAs(live)) {
      return;
    }
    if (phase == 'request') {
      final state = _outboundAttachments[id];
      if (data.length != 7 ||
          state == null ||
          state.peerDeviceId != sender.deviceId ||
          data['recipient'] != sender.deviceId ||
          data['message'] != state.messageId ||
          _pending[this]?.containsKey(id) == true) {
        return;
      }
      final copy = _bindMailRequest(
        outbound: state,
        token: token,
        expiresAt: deadline,
      );
      if (copy == null ||
          data['binding'] != copy.binding ||
          !_retainMailCopy(copy)) {
        return;
      }
    } else if (phase == 'ready') {
      final copy = _pending[this]?[id];
      final object = data['object'];
      final signature = data['signature'];
      if (data.length != 11 ||
          copy == null ||
          copy.inbound == null ||
          copy.notice != null ||
          copy.peer.deviceId != sender.deviceId ||
          copy.token != token ||
          copy.expiresAt != deadline ||
          copy.binding != data['binding'] ||
          copy.recipient != data['recipient'] ||
          copy.message != data['message'] ||
          data['length'] is! int ||
          data['length'] != copy.file.sizeBytes + 16 ||
          data['digest'] is! String ||
          object is! String ||
          object != _mailCopyObject(copy) ||
          signature is! String ||
          signature.length != 88 ||
          !_ownsMailCopy(copy)) {
        return;
      }
      try {
        copy.notice = SignedRetainedEmail(
          senderDeviceId: sender.deviceId,
          messageId: copy.message,
          descriptor: ProviderDescriptor(
            providerId: 'email',
            transferId: id,
            objectId: object,
            recipientId: copy.recipient,
            length: data['length'] as int,
            digest: data['digest'] as String,
            expiresAtMs: deadline,
          ),
          signatureBase64: signature,
        );
      } on FormatException {
        return;
      }
    } else {
      return;
    }
    notifyListeners();
  }

  Future<bool> _signalPersonalCopy(
    _MailCopyRequest copy,
    bool Function() permitted, [
    SignedRetainedEmail? ready,
  ]) async {
    final me = _requireIdentity();
    final peer = _contactByDeviceId(copy.peer.deviceId);
    if (peer == null || !permitted()) return false;
    // There is no top-level attachmentId or relay grant for an older
    // reader to interpret. The request itself cannot trigger an email.
    final envelope = await _crypto.encryptPayloadEnvelope(
      kind: 'attachment_blobs',
      messageId: _randomId('ablob'),
      conversationId: _crypto.conversationIdFor(peer.deviceId),
      senderAccountId: me.accountId,
      senderDeviceId: me.deviceId,
      recipientDeviceId: peer.deviceId,
      contact: peer,
      plaintext: jsonEncode({'retainedEmailV1': copy.control(ready)}),
    );
    if (!permitted()) return false;
    await _deliverToContact(
      contact: peer,
      recipientDeviceId: peer.deviceId,
      envelope: envelope,
      allowedUnifiedKinds: const {
        TransportKind.lan,
        TransportKind.iroh,
        TransportKind.conestRelay,
      },
      allowForwarding: false,
      beforeHandoff: () {
        if (!permitted()) {
          throw const TransportSendCancelled('File copy retired.');
        }
      },
    );
    return permitted();
  }

  RetainedEmailAction? emailCopyAction(String id) {
    if (!_vaultStore.enableProviderReservationTrial || _review[this] != null) {
      return null;
    }
    final copy = _pending[this]?[id];
    if (copy != null) {
      if (copy.reading || !copy.current()) return null;
      final outbound = copy.outbound;
      if (outbound != null) {
        return outbound.retainedSubmission == null &&
                _attempted[outbound] != true
            ? RetainedEmailAction.send
            : null;
      }
      return copy.notice == null ? null : RetainedEmailAction.download;
    }
    final state = _inboundAttachments[id];
    if (state == null ||
        !_mayRequestMail(state) ||
        (_pending[this]?.length ?? 0) >= 16) {
      return null;
    }
    final channel = _retainedEmailAccount;
    final peer = _contactByDeviceId(state.peerDeviceId);
    if (channel == null ||
        peer == null ||
        !_mailSelection(channel, peer, state.descriptor.sizeBytes)) {
      return null;
    }
    final other = EmailAddress.tryParse(peer.carrierAddress(_kind) ?? '');
    return other != null && other.mail != channel.config.mail
        ? RetainedEmailAction.request
        : null;
  }

  RetainedEmailReview? reviewEmailCopy(String id) {
    final action = emailCopyAction(id);
    if (action == null) return null;
    final copy = action == RetainedEmailAction.request
        ? _bindMailRequest(
            inbound: _inboundAttachments[id]!,
            token: MailCopyMessage.newObject(),
            expiresAt: _now().millisecondsSinceEpoch + _lifetimeMs,
          )
        : _pending[this]?[id];
    if (copy == null) return null;
    late final RetainedEmailReview review;
    bool current() =>
        identical(_review[this], review) &&
        !review._stop.isCompleted &&
        copy.current() &&
        (action == RetainedEmailAction.request && !review._started
            ? (_pending[this]?[id] == null)
            : identical(_pending[this]?[id], copy));

    Future<bool> submit() async {
      final plan = ProviderCoordinator.plan(
        sealedBytes: copy.file.sizeBytes + 16,
        remainingMs: copy.expiresAt - _now().millisecondsSinceEpoch,
      );
      if (plan == null) return false;
      final timer = Timer(
        Duration(milliseconds: plan.timeoutMs),
        review.cancel,
      );
      try {
        switch (action) {
          case RetainedEmailAction.request:
            if (!_retainMailCopy(copy)) return false;
            review._withdraw = () => _forgetMailCopy(copy);
            if (!await _signalPersonalCopy(copy, current)) return false;
            review._withdraw = null;
            return true;
          case RetainedEmailAction.send:
            return await _sendPersonalCopy(copy, review, current);
          case RetainedEmailAction.download:
            return await _acceptPersonalCopy(copy, review, current);
        }
      } finally {
        timer.cancel();
      }
    }

    review = RetainedEmailReview._(action, copy, current, submit, () {
      if (identical(_review[this], review)) _review[this] = null;
      if (review._started && action == RetainedEmailAction.send) {
        _forgetMailCopy(copy);
      }
      if (!_disposed) _scheduleTransferVisualUpdate();
    });
    _review[this] = review;
    return review;
  }

  Future<bool> _sendPersonalCopy(
    _MailCopyRequest copy,
    RetainedEmailReview review,
    bool Function() current,
  ) async {
    final state = copy.outbound!;
    if (!current() ||
        state.retainedSubmission != null ||
        _attempted[state] == true) {
      return false;
    }
    final turn = review._turn = _privateCarrierTurn(_kind, current);
    if (turn == null) return false;
    final prepared = await _prepareSignedMail(
      state,
      _requireIdentity().deviceId,
      _mailCopyObject(copy),
      copy.expiresAt,
      () => turn.current,
    );
    if (prepared == null || !turn.current) return false;
    final offer = prepared.offer;
    final account = PersonalMailObject.bind(
      channel: copy.channel,
      otherMailbox: copy.otherMailbox,
      descriptor: offer.descriptor,
      outbound: true,
      allowed: current,
      connectionAllowed: () => turn.current,
    );
    if (account == null) return false;
    final result = await _submitRetainedEmail(
      messageId: copy.message,
      descriptor: offer.descriptor,
      account: _PacedTrialSmtp(account, turn),
      access: _RetainedCopyAccess(offer.descriptor, current),
      prepared: prepared.block,
      consent: current,
      enrollFresh: true,
      onStarted: (submission) {
        review._submission = submission;
        _attempted[state] = true;
      },
    );
    // Unknown outcomes cannot be announced, refunded or retried.
    if (result != MailSubmission.accepted || !current()) return false;
    return _signalPersonalCopy(copy, current, offer);
  }

  Future<bool> _acceptPersonalCopy(
    _MailCopyRequest copy,
    RetainedEmailReview review,
    bool Function() current,
  ) async {
    final state = copy.inbound!;
    final offer = copy.notice!;
    if (!current() || !_mayRequestMail(state)) return false;
    // After acceptance the ordinary scheduler owns this grant, independently
    // of the dialog, until verification, a pause, expiry or peer fallback.
    bool active() => _ownsMailCopy(copy);
    final turn = _privateCarrierTurn(_kind, active);
    if (turn == null) return false;
    final account = PersonalMailObject.bind(
      channel: copy.channel,
      otherMailbox: copy.otherMailbox,
      descriptor: offer.descriptor,
      outbound: false,
      allowed: active,
      connectionAllowed: () => turn.current,
    );
    if (account == null) {
      turn.cancel();
      return false;
    }
    copy.reading = true;
    review._withdraw = () {
      turn.cancel();
      _forgetMailCopy(copy);
    };
    final revoke = await offerSignedRetainedEmail(
      offer: offer,
      account: _PacedPersonalRead(account, turn),
      access: _RetainedCopyAccess(offer.descriptor, active),
      release: () {
        turn.cancel();
        _forgetMailCopy(copy, release: false);
      },
    );
    if (revoke == null) return false;
    if (!current()) {
      revoke();
      return false;
    }
    copy.withdraw = revoke;
    await acceptIncomingAttachment(copy.file.id);
    if (!state.accepted ||
        state.awaitingAcceptance ||
        review._stop.isCompleted) {
      return false;
    }
    review._withdraw = null;
    return true;
  }
}
