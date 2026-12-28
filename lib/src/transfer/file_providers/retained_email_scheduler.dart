part of '../../messenger_controller.dart';

/// Local trial handoff. No new field is added to the deployed wire offer.
/// The selected mailbox receives only the signed descriptor and sealed bytes.
final class SignedRetainedEmail {
  const SignedRetainedEmail({
    required this.senderDeviceId,
    required this.messageId,
    required this.descriptor,
    required this.signatureBase64,
  });

  final String senderDeviceId;
  final String messageId;
  final ProviderDescriptor descriptor;
  final String signatureBase64;

  static List<int> _bytes(
    String sender,
    String message,
    ProviderDescriptor descriptor,
  ) => utf8.encode(
    jsonEncode([
      'conest.retained.email.v1',
      sender,
      message,
      descriptor.binding,
    ]),
  );
}

/// The account owner independently checks the exact descriptor and the
/// selected recipient. This trial port has no installed SMTP implementation.
typedef RetainedEmailOwner =
    ({AccountSmtp account, ProviderAccess access})? Function(
      SignedRetainedEmail offer,
    );

/// [queued] is the ordinary file operation. [submission] tracks only the
/// additional mail handoff. Cancelling mail leaves the peer transfer alone.
final class RetainedEmailAttachment {
  RetainedEmailAttachment._(this.messageId, this._recipient, this._size);
  final String messageId;
  final String _recipient;
  final int _size;
  late final Future<void> queued;
  final _outcome = Completer<MailSubmission>();
  Future<MailSubmission> get submission => _outcome.future;
  SignedRetainedEmail? _offer;
  SignedRetainedEmail? get offer => _offer;
  Future<MailSubmission> Function(_OutboundAttachmentState)? _issue;
  void Function()? _release;
  bool _submitting = false;
  _OutboundAttachmentState? _bound;

  void cancel() =>
      _finish(_submitting ? MailSubmission.uncertain : MailSubmission.skipped);

  void _finish(MailSubmission result) {
    if (_outcome.isCompleted) return;
    _outcome.complete(result);
    _issue = null;
    final release = _release;
    _release = null;
    release?.call();
  }

  Future<void> _dispatch(_OutboundAttachmentState state) async {
    final issue = _issue;
    if (issue == null) return;
    // The usual offer may be retried. Never repeat the mailbox operation.
    _issue = null;
    try {
      _finish(await issue(state));
    } catch (_) {
      cancel();
    }
  }
}

/// One bulk turn from the selected account's existing limiter, shared
/// with chats and forwarding. A channel using TurnToken consumes it once.
final class _PacedTrialSmtp implements AccountSmtp {
  _PacedTrialSmtp(this.account, this.turn);
  final AccountSmtp account;
  final HolderTurn turn;

  @override
  String get mailbox => account.mailbox;
  @override
  Object get incarnation => account.incarnation;
  @override
  bool permits(ProviderDescriptor descriptor) => account.permits(descriptor);
  @override
  Future<Uint8List> encode(Uint8List sealed, Future<void> cancelled) =>
      account.encode(sealed, cancelled);

  @override
  Future<void> submit(
    Uint8List message,
    Future<void> cancelled, {
    required bool Function() authorize,
  }) => turn.withAccountTurn(
    (check) => runZoned(
      () => account.submit(
        message,
        cancelled,
        authorize: () {
          check();
          if (!authorize()) return false;
          check();
          return true;
        },
      ),
      zoneValues: {TurnToken.zoneKey: TurnToken()},
    ),
  );
}

extension RetainedEmailScheduler on MessengerController {
  static final _selected = Expando<RetainedEmailAttachment>();
  static final _verifying =
      Expando<({_InboundAttachmentState state, Object token})>();

  void _cancelRetainedVerification([_InboundAttachmentState? paused]) {
    if (paused == null || identical(paused, _verifying[this]?.state)) {
      _verifying[this] = null;
    }
  }

  /// Explicit trial only. Null means no send was started. Once admitted,
  /// the ordinary direct send owns retries and recipient completion. Only
  /// its first successful offer may trigger this separate, one-use copy.
  RetainedEmailAttachment? sendRetainedEmailAttachment({
    required ContactRecord contact,
    required StagedAttachment source,
    required int expiresAtMs,
    required bool Function() consent,
    required RetainedEmailOwner owner,
  }) {
    const kind = TransportKind.deltaChat;
    if (!_vaultStore.enableProviderReservationTrial ||
        _selected[this] != null ||
        _disposed ||
        _contactApprovalOwner == null ||
        _historyClosing ||
        source.sizeBytes <= 0 ||
        source.sizeBytes > MessengerController._attachmentChunkSize ||
        expiresAtMs <= 0 ||
        expiresAtMs > 9007199254740991) {
      return null;
    }
    final me = identity;
    final channel = _retainedEmailAccount;
    final recipient = contact.deviceId;
    if (me == null ||
        channel == null ||
        recipient == me.deviceId ||
        _vaultStore.providerReservationsFor(me, channel.config.mail) == null ||
        !_retainedContactAllowed(contact)) {
      return null;
    }
    final window = ProviderCoordinator.plan(
      sealedBytes: source.sizeBytes + 16,
      remainingMs: expiresAtMs - _now().millisecondsSinceEpoch,
    );
    if (window == null) return null;
    final generation = _contactApprovalGeneration;
    final attempt = RetainedEmailAttachment._(
      _randomId('msg'),
      recipient,
      source.sizeBytes,
    );
    _selected[this] = attempt;

    bool approved() {
      try {
        return consent();
      } catch (_) {
        return false;
      }
    }

    bool current() {
      if (attempt._outcome.isCompleted || !approved()) return false;
      final peer = _contactByDeviceId(recipient);
      return !attempt._outcome.isCompleted &&
          identical(_selected[this], attempt) &&
          identical(generation, _contactApprovalGeneration) &&
          identical(channel, _retainedEmailAccount) &&
          expiresAtMs > _now().millisecondsSinceEpoch &&
          peer != null &&
          _retainedContactAllowed(peer) &&
          _retainedPolicyAllows(peer, kind, source.sizeBytes) &&
          peer.accountId == contact.accountId &&
          peer.pairingRequestId == contact.pairingRequestId &&
          peer.revivedAt == contact.revivedAt &&
          MessengerController._sameKeys(peer, contact);
    }

    final turn = _privateCarrierTurn(kind, current);
    if (turn == null) {
      if (identical(_selected[this], attempt)) _selected[this] = null;
      return null;
    }
    final timer = Timer(
      Duration(milliseconds: window.timeoutMs),
      attempt.cancel,
    );
    attempt._release = () {
      timer.cancel();
      turn.cancel();
      if (identical(_selected[this], attempt)) _selected[this] = null;
      final state = attempt._bound;
      attempt._bound = null;
      if (state != null && identical(state.retainedTrial, attempt)) {
        state.retainedTrial = null;
        if (attempt._submitting) state.retainedSubmission?.cancel();
      }
    };
    attempt._issue = (state) async {
      final file = state.descriptor;
      bool permitted() =>
          turn.current &&
          identical(attempt, state.retainedTrial) &&
          identical(state, _outboundAttachments[file.id]) &&
          _isActiveOutbound(recipient, file.id) &&
          !state.paused &&
          !state.peerVerifying;
      if (!permitted() ||
          state.requiresLan ||
          state.lanOnly ||
          state.servesOwnDevice ||
          file.protocolVersion != 2 ||
          file.chunkCount != 1 ||
          file.chunkSize != MessengerController._attachmentChunkSize ||
          file.chunkHashes.isNotEmpty ||
          file.sizeBytes <= 0 ||
          file.sizeBytes > file.chunkSize) {
        return MailSubmission.skipped;
      }
      final block = await _readOutboundAttachmentBlock(state, 0);
      if (!permitted() ||
          base64Encode(block.hash) != file.fileHashBase64 ||
          block.ciphertext.length != file.sizeBytes + 16) {
        return MailSubmission.skipped;
      }
      final digest = await PieceAttempt.digest(block.ciphertext);
      if (!permitted()) return MailSubmission.skipped;
      final descriptor = ProviderDescriptor(
        providerId: 'email',
        transferId: file.id,
        objectId: _randomId('piece'),
        recipientId: recipient,
        length: block.ciphertext.length,
        digest: digest,
        expiresAtMs: expiresAtMs,
      );
      final signature = await _crypto.signInstallationBytes(
        SignedRetainedEmail._bytes(me.deviceId, attempt.messageId, descriptor),
      );
      if (!permitted()) return MailSubmission.skipped;
      final offer = SignedRetainedEmail(
        senderDeviceId: me.deviceId,
        messageId: attempt.messageId,
        descriptor: descriptor,
        signatureBase64: signature,
      );
      final selected = owner(offer);
      if (selected == null ||
          !identical(channel, selected.account.incarnation) ||
          !permitted()) {
        return MailSubmission.skipped;
      }
      attempt._offer = offer;
      attempt._submitting = true;
      return _submitRetainedEmail(
        messageId: attempt.messageId,
        descriptor: descriptor,
        account: _PacedTrialSmtp(selected.account, turn),
        access: selected.access,
        prepared: block,
        trial: attempt,
        consent: approved,
      );
    };

    Future<void> queue() async {
      try {
        await sendAttachmentSource(
          contact: contact,
          source: source,
          caption: source.caption,
          outgoingMessageId: attempt.messageId,
        );
        if (attempt._bound == null) attempt.cancel();
      } catch (_) {
        attempt.cancel();
        rethrow;
      }
    }

    attempt.queued = queue();
    return attempt;
  }

  /// Bound once, before the ordinary queue can activate the file. A journal
  /// restore recreates only the peer transfer, never an old account grant.
  void _bindRetainedMail(_OutboundAttachmentState state) {
    final active = _selected[this];
    if (active == null ||
        active._bound != null ||
        active._recipient != state.peerDeviceId ||
        active.messageId != state.messageId) {
      return;
    }
    active._bound = state;
    state.retainedTrial = active;
  }

  /// Reauthenticate the out-of-band descriptor with this contact's installed
  /// key. The selected IMAP account and recipient policy must agree too.
  Future<void Function()?> offerSignedRetainedEmail({
    required SignedRetainedEmail offer,
    required ObjectImap account,
    required ProviderAccess access,
  }) async {
    final descriptor = offer.descriptor;
    if (!_vaultStore.enableProviderReservationTrial ||
        _verifying[this] != null ||
        descriptor.providerId != 'email' ||
        descriptor.groupId != null ||
        offer.messageId.isEmpty ||
        offer.messageId.length > 128 ||
        offer.senderDeviceId.isEmpty ||
        offer.senderDeviceId.length > 128 ||
        offer.signatureBase64.length != 88 ||
        descriptor.expiresAtMs <= _now().millisecondsSinceEpoch ||
        identity?.deviceId != descriptor.recipientId) {
      return null;
    }
    final peer = _contactByDeviceId(offer.senderDeviceId);
    final state = _inboundAttachments[descriptor.transferId];
    final channel = _retainedEmailAccount;
    final generation = _contactApprovalGeneration;
    if (peer == null ||
        state == null ||
        channel == null ||
        !_retainedContactAllowed(peer) ||
        !_retainedPolicyAllows(
          peer,
          TransportKind.deltaChat,
          state.descriptor.sizeBytes,
        ) ||
        state.peerDeviceId != peer.deviceId ||
        state.messageId != offer.messageId ||
        descriptor.length != state.descriptor.sizeBytes + 16) {
      return null;
    }
    final previous = state.retainedProvider;
    final token = Object();
    _verifying[this] = (state: state, token: token);
    try {
      final source = RetainedProviderSource.email(account);
      if (!source.ownedBy(channel, 'email') ||
          !await _crypto.verifyInstallationBytes(
            bytes: SignedRetainedEmail._bytes(
              peer.deviceId,
              offer.messageId,
              descriptor,
            ),
            signatureBase64: offer.signatureBase64,
            publicKeyBase64: peer.signingPublicKeyBase64!,
          ) ||
          !identical(token, _verifying[this]?.token) ||
          !identical(generation, _contactApprovalGeneration) ||
          !identical(channel, _retainedEmailAccount) ||
          !identical(state, _inboundAttachments[descriptor.transferId]) ||
          !identical(previous, state.retainedProvider)) {
        return null;
      }
      final live = _contactByDeviceId(peer.deviceId);
      if (live == null ||
          live.accountId != peer.accountId ||
          live.revivedAt != peer.revivedAt ||
          live.pairingRequestId != peer.pairingRequestId ||
          !MessengerController._sameKeys(peer, live)) {
        return null;
      }
      return offerRetainedProvider(
        senderDeviceId: peer.deviceId,
        messageId: offer.messageId,
        descriptor: descriptor,
        source: source,
        access: access,
      );
    } catch (_) {
      return null;
    } finally {
      if (identical(token, _verifying[this]?.token)) _verifying[this] = null;
    }
  }
}
