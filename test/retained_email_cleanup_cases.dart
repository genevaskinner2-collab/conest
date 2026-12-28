part of 'messenger_controller_test.dart';

/// Local message IDs and UID sets only. There is deliberately no transport
/// method on this account that can reach the carrier's mailbox.
class _TrialSentFolder implements RetainedSentMailbox, SentCopyJournal {
  _TrialSentFolder(this.smtp)
    : incarnation = smtp.incarnation,
      scope = (accountId: smtp.mailbox, mailbox: 'Sent', uidValidity: 37) {
    final binding = smtp.descriptor.binding;
    owned = (scope: scope, uid: 41, binding: binding);
    sent[41] = binding;
    sent[42] = 'unrelated message';
  }

  final _TrialOutbox smtp;
  final sent = <int, String>{};
  SentCopy? owned;
  bool completed = true;
  bool permitted = true;
  bool consent = true;
  bool lostReply = false;
  int reads = 0;
  int deletes = 0;
  Completer<void>? turn;
  final queued = Completer<void>();
  bool Function()? lateGrant;

  @override
  Object incarnation;
  @override
  Object selection = Object();
  @override
  MailScope scope;

  @override
  SentCopy? ownedCopy(String binding) =>
      owned?.binding == binding ? owned : null;
  @override
  bool hasAuthenticatedCompletion(String binding) =>
      completed && binding == smtp.descriptor.binding;
  @override
  bool permitsCleanup(SentCopy copy) => permitted && copy == owned;

  @override
  Future<bool> matches(
    SentCopy copy, {
    required Future<void> cancelled,
    required bool Function() authorize,
  }) async {
    if (!authorize()) return false;
    reads++;
    return copy.scope == scope && sent[copy.uid] == copy.binding;
  }

  @override
  Future<bool> deleteExact(
    SentCopy copy, {
    required Future<void> cancelled,
    required bool Function() authorize,
  }) async {
    lateGrant = authorize;
    if (!queued.isCompleted) queued.complete();
    if (turn case final gate?) await gate.future;
    if (copy.scope != scope || sent[copy.uid] != copy.binding || !authorize()) {
      return false;
    }
    deletes++;
    if (lostReply) throw StateError('Unknown UID result');
    sent.remove(copy.uid);
    return true;
  }

  RetainedCleanupAttempt? begin() => smtp.transfer.sender.cleanupRetainedEmail(
    messageId: smtp.row.id,
    descriptor: smtp.descriptor,
    access: smtp,
    journal: this,
    mailbox: this,
    consent: () => consent,
  );
  Future<MailCleanupResult> tryCleanup() => begin()!.result;
}

/// Lightweight, empty carrier inbox, for selecting an account without
/// opening a network connection. It has no provider commands or SMTP.
class _TrialCarrierInbox implements MailSocket {
  _TrialCarrierInbox() {
    _reply('* OK ready');
  }

  static Future<MailSocket> connect(
    String host,
    int port, {
    required bool tls,
  }) async {
    if (host != 'chat.test' || port != 993 || !tls) {
      throw StateError('The trial has no external mail transport');
    }
    return _TrialCarrierInbox();
  }

  final _input = StreamController<Uint8List>();

  void _reply(String line) =>
      _input.add(Uint8List.fromList(latin1.encode('$line\r\n')));

  @override
  Stream<Uint8List> get input => _input.stream;

  @override
  void write(List<int> bytes) {
    final parts = latin1.decode(bytes).trim().split(' ');
    final tag = parts.first;
    switch (parts[1]) {
      case 'LOGIN':
      case 'LOGOUT':
        break;
      case 'CAPABILITY':
        _reply('* CAPABILITY IMAP4rev1');
      case 'SELECT':
        _reply('* OK [UIDVALIDITY 72]');
        _reply('* OK [UIDNEXT 1]');
      case 'UID' when parts[2] == 'SEARCH':
        _reply('* SEARCH');
      default:
        _reply('$tag NO unsupported');
        return;
    }
    _reply('$tag OK');
  }

  @override
  Future<void> close() => _input.close();
}

/// One immutable copy of the exact SMTP handoff. The signing key comes
/// from the receiver's pairing and the account selection stays local.
class _TrialSignedInbox implements ObjectImap, ProviderAccess {
  _TrialSignedInbox(this.transfer, this.message)
    : incarnation = transfer.receiver.emailChannel!;

  final _TrialTransfer transfer;
  final Uint8List message;
  @override
  final Object incarnation;
  @override
  Object selection = Object();
  String? _verified;
  int reads = 0;
  int decodes = 0;
  Future<void>? _stop;

  static List<int> signedBytes(
    _TrialTransfer transfer,
    ProviderDescriptor offer,
  ) => utf8.encode(
    jsonEncode([
      'conest.offline.signed-piece.test',
      transfer.senderId,
      transfer.recipientId,
      transfer.message.id,
      offer.binding,
    ]),
  );

  Future<void> verify(ProviderDescriptor offer, String signature) async {
    _verified = null;
    final receiver = transfer.receiver;
    final signer = receiver.contacts.single;
    final verified =
        await CryptoService(
          identityProvider: () => receiver.identity!,
        ).verifyInstallationBytes(
          bytes: signedBytes(transfer, offer),
          signatureBase64: signature,
          publicKeyBase64: signer.signingPublicKeyBase64!,
        );
    if (verified && signer.deviceId == transfer.senderId) {
      _verified = offer.binding;
    }
  }

  @override
  String get recipientId => transfer.receiver.identity!.deviceId;
  @override
  bool authenticates(ProviderDescriptor descriptor) =>
      descriptor.binding == _verified && descriptor.recipientId == recipientId;
  @override
  bool allowsRetention(ProviderDescriptor descriptor) => transfer.consent;
  @override
  bool isMember(String groupId, String membershipId, String recipientId) =>
      false;
  @override
  bool permits(ProviderDescriptor descriptor) =>
      identical(incarnation, transfer.receiver.emailChannel) &&
      authenticates(descriptor) &&
      allowsRetention(descriptor);

  @override
  Future<Uint8List?> peek(
    int maxBytes,
    Future<void> cancelled, {
    required bool Function() authorize,
  }) async {
    if (reads != 0 || message.length > maxBytes || !authorize()) return null;
    reads++;
    _stop = cancelled;
    return message;
  }

  @override
  Future<Uint8List?> decode(
    Uint8List bytes,
    int maxBytes,
    Future<void> cancelled,
  ) async {
    if (!identical(_stop, cancelled) ||
        bytes.length != maxBytes ||
        identical(bytes, message)) {
      return null;
    }
    decodes++;
    return bytes;
  }

  void Function()? stage(ProviderDescriptor descriptor) =>
      transfer.receiver.offerRetainedProvider(
        senderDeviceId: transfer.senderId,
        messageId: transfer.message.id,
        descriptor: descriptor,
        access: this,
        source: RetainedProviderSource.email(this),
      );
}

void registerRetainedEmailCleanupCases() {
  group('M53 retained provider controller Sent copy', () {
    const mail = TransportKind.deltaChat;

    RetainedEmailAttachment? select(
      _TrialTransfer transfer,
      RetainedEmailOwner owner, {
      bool Function()? consent,
    }) => transfer.sender.sendRetainedEmailAttachment(
      contact: transfer.sender.contacts.single,
      source: StagedAttachment(
        id: 'selection',
        fileName: 'stored-piece.bin',
        mimeType: 'application/octet-stream',
        sizeBytes: transfer.bytes.length,
        bytes: transfer.bytes,
      ),
      expiresAtMs: DateTime.now()
          .add(const Duration(minutes: 5))
          .millisecondsSinceEpoch,
      consent: consent ?? () => transfer.consent,
      owner: owner,
    );

    test(
      'scheduled send stays disabled even with a selected account',
      () async {
        final transfer = _TrialTransfer();
        await transfer.start(
          enabled: false,
          outbox: true,
          trialMailbox: _TrialCarrierInbox.connect,
        );
        final sender = transfer.sender;
        final before = sender.messagesFor(transfer.recipientId).length;
        expect(select(transfer, (_) => fail('Trial is off')), isNull);
        expect(sender.messagesFor(transfer.recipientId), hasLength(before));
      },
    );

    test(
      'scheduled consent failure and late SMTP reply release the selection',
      () async {
        final transfer = _TrialTransfer();
        late RetainedEmailAttachment attempt;
        late _TrialOutbox smtp;
        final reply = Completer<void>();
        await transfer.start(
          outbox: true,
          trialMailbox: _TrialCarrierInbox.connect,
          issue: (f) async {
            expect(
              select(
                f,
                (_) => fail('Consent failed'),
                consent: () => throw StateError('No grant'),
              ),
              isNull,
            );
            attempt = select(f, (offer) {
              smtp = _TrialOutbox.fromOffer(f, offer)..reply = reply;
              return (account: smtp, access: smtp);
            })!;
            await attempt.queued;
          },
        );
        await _waitForIroh(
          () => attempt.offer != null && smtp.dispatched.isCompleted,
          reason: 'SMTP did not issue the selected handoff',
        );
        attempt.cancel();
        expect(
          await attempt.submission.timeout(const Duration(seconds: 1)),
          MailSubmission.uncertain,
        );
        var checked = false;
        expect(
          select(
            transfer,
            (_) => fail('No fresh grant'),
            consent: () {
              checked = true;
              return false;
            },
          ),
          isNull,
        );
        expect(checked, isTrue);
        reply.complete();
        await Future<void>.delayed(Duration.zero);
        expect(await smtp.send(), MailSubmission.uncertain);
        expect(smtp.issued, 1);
        expect(await smtp.status(), (
          submission: ProviderClaimState.uncertain,
          recipientConfirmed: false,
        ));
      },
    );

    test(
      'scheduled signed attachment uses one shared turn and one verified read',
      () async {
        final transfer = _TrialTransfer();
        late RetainedEmailAttachment attempt;
        late _TrialOutbox smtp;
        late NetworkLimiter budget;
        late double used;
        int selections = 0;
        await transfer.start(
          outbox: true,
          trialMailbox: _TrialCarrierInbox.connect,
          issue: (f) async {
            budget = f.sender.limiterForTesting(mail)!;
            used = budget.usedShare;
            transfer.consent = false;
            expect(select(f, (_) => fail('No consent')), isNull);
            transfer.consent = true;
            attempt = select(f, (offer) {
              selections++;
              smtp = _TrialOutbox.fromOffer(f, offer);
              return (account: smtp, access: smtp);
            })!;
            expect(select(f, (_) => fail('Concurrent trial')), isNull);
            await attempt.queued;
          },
        );
        expect(
          await attempt.submission.timeout(const Duration(seconds: 5)),
          MailSubmission.accepted,
        );
        final signed = attempt.offer!;
        expect(signed.senderDeviceId, transfer.senderId);
        expect(signed.messageId, transfer.message.id);
        expect(attempt.messageId, transfer.message.id);
        expect(signed.descriptor.transferId, transfer.id);
        expect(signed.descriptor.recipientId, transfer.recipientId);
        expect(signed.descriptor.length, transfer.bytes.length + 16);
        expect(
          signed.descriptor.digest,
          hashes.sha256.convert(smtp.submitted!).toString(),
        );
        expect(selections, 1);
        expect(smtp.paced, isTrue);
        expect(smtp.issued, 1);
        expect(
          budget.usedShare - used,
          closeTo(1 / budget.budget.quota!, 1e-8),
        );
        expect(await smtp.status(), (
          submission: ProviderClaimState.accepted,
          recipientConfirmed: false,
        ));
        expect(await smtp.send(), MailSubmission.uncertain);
        expect(smtp.issued, 1);
        await transfer.receiver.enableOwnEmailCarrier(
          mail: 'recipient@chat.test',
          password: 'synthetic',
          imapHost: 'chat.test',
          smtpHost: 'chat.test',
        );
        // The account independently authorizes these bytes. A signature
        // from the paired sender must still cover this exact file.
        final inbox = _TrialSignedInbox(transfer, smtp.submitted!)
          .._verified = signed.descriptor.binding;
        Future<void Function()?> stage(SignedRetainedEmail offer) =>
            transfer.receiver.offerSignedRetainedEmail(
              offer: offer,
              account: inbox,
              access: inbox,
            );
        final wrong = SignedRetainedEmail(
          senderDeviceId: signed.senderDeviceId,
          messageId: signed.messageId,
          descriptor: signed.descriptor,
          signatureBase64: base64Encode(Uint8List(64)),
        );
        expect(await stage(wrong), isNull);
        final pending = stage(signed);
        final now = DateTime.now().toUtc().add(const Duration(minutes: 1));
        transfer.receiver.applyPeerContentRefusalsForTesting(
          transfer.senderId,
          ContentRefusals.none
              .withRefused(mail, ContentClass.fileSmall, true)
              .toJson(),
          sentAt: now,
        );
        transfer.receiver.applyPeerContentRefusalsForTesting(
          transfer.senderId,
          ContentRefusals.none.toJson(),
          sentAt: now.add(const Duration(seconds: 1)),
        );
        expect(await pending, isNull);
        expect(inbox.reads, 0);
        expect(await stage(signed), isNotNull);
        final sources = transfer.receiver.blockSourcesForTesting(transfer.id)!;
        await transfer.receiver.acceptIncomingAttachment(transfer.id);
        await _waitForIroh(() {
          unawaited(transfer.sender.pollNow());
          return smtp.row.state == DeliveryState.delivered ||
              smtp.row.state == DeliveryState.read;
        }, reason: 'Missing file completion for the scheduled mail handoff');
        expect(inbox.reads, 1);
        expect(inbox.decodes, 1);
        expect(sources.deliveredBy(const BlockSource.retained('email')), 1);
        expect(transfer.requests, 0);
        expect(
          transfer.receiver.attachmentBytesFor(transfer.id),
          transfer.bytes,
        );
        expect(await smtp.status(), (
          submission: ProviderClaimState.accepted,
          recipientConfirmed: true,
        ));
        expect(
          await _TrialSentFolder(smtp).tryCleanup(),
          MailCleanupResult.deleted,
        );
      },
    );

    test(
      'scheduled withdrawal discards a pending turn but keeps peer delivery',
      () async {
        final transfer = _TrialTransfer();
        late RetainedEmailAttachment attempt;
        late _TrialOutbox smtp;
        late NetworkLimiter budget;
        late double used;
        await transfer.start(
          outbox: true,
          trialMailbox: _TrialCarrierInbox.connect,
          issue: (f) async {
            budget = f.sender.limiterForTesting(mail)!;
            attempt = select(f, (offer) {
              smtp = _TrialOutbox.fromOffer(f, offer);
              used = budget.usedShare;
              f.sender.noteServerSlowDownForTesting(
                mail,
                const Duration(seconds: 1),
              );
              return (account: smtp, access: smtp);
            })!;
            await attempt.queued;
          },
        );
        await _waitForIroh(
          () => budget.queueLength == 1,
          reason: 'One scheduled mail command should wait for the account',
        );
        final sender = transfer.sender;
        final now = DateTime.now().toUtc().add(const Duration(minutes: 1));
        final refusal = ContentRefusals.none.withRefused(
          mail,
          ContentClass.fileSmall,
          true,
        );
        sender.applyPeerContentRefusalsForTesting(
          transfer.recipientId,
          refusal.toJson(),
          sentAt: now,
        );
        sender.applyPeerContentRefusalsForTesting(
          transfer.recipientId,
          ContentRefusals.none.toJson(),
          sentAt: now.add(const Duration(seconds: 1)),
        );
        expect(
          await attempt.submission.timeout(const Duration(seconds: 1)),
          MailSubmission.uncertain,
        );
        await _waitForIroh(
          () => budget.queueLength == 0,
          reason: 'The retired turn did not drain from the account',
        );
        expect(budget.usedShare, used);
        expect(smtp.waiting.isCompleted, isFalse);
        expect(smtp.issued, 0);
        expect(await smtp.status(), (
          submission: ProviderClaimState.uncertain,
          recipientConfirmed: false,
        ));
        transfer.relay.shouldFailStore = null;
        await transfer.receiver.acceptIncomingAttachment(transfer.id);
        await _waitForIroh(() {
          unawaited(sender.pollNow());
          unawaited(transfer.receiver.pollNow());
          return smtp.row.state == DeliveryState.delivered ||
              smtp.row.state == DeliveryState.read;
        }, reason: 'Cancelling the extra copy must leave peer download usable');
        expect(
          transfer.receiver.attachmentBytesFor(transfer.id),
          transfer.bytes,
        );
        expect(smtp.issued, 0);
      },
    );

    test(
      'scheduled attachment rejects an unrelated mailbox before encoding',
      () async {
        final transfer = _TrialTransfer();
        late RetainedEmailAttachment attempt;
        late _TrialOutbox smtp;
        await transfer.start(
          outbox: true,
          trialMailbox: _TrialCarrierInbox.connect,
          issue: (f) async {
            attempt = select(f, (offer) {
              smtp = _TrialOutbox.fromOffer(f, offer)..incarnation = Object();
              return (account: smtp, access: smtp);
            })!;
            await attempt.queued;
          },
        );
        expect(
          await attempt.submission.timeout(const Duration(seconds: 5)),
          MailSubmission.skipped,
        );
        expect(attempt.offer, isNull);
        expect(smtp.encoded, 0);
        expect(smtp.issued, 0);
        expect(smtp.row.state.awaitsRecipientAck, isTrue);
      },
    );

    Future<_TrialSentFolder> prepare({bool lost = false}) async {
      final transfer = _TrialTransfer();
      await transfer.start(outbox: true);
      final smtp = _TrialOutbox(transfer)..loseReply = lost;
      expect(
        await smtp.send(),
        lost ? MailSubmission.uncertain : MailSubmission.accepted,
      );
      return _TrialSentFolder(smtp);
    }

    Future<void> confirm(_TrialSentFolder folder) async {
      final smtp = folder.smtp;
      final transfer = smtp.transfer;
      expect(transfer.stage(), isNotNull);
      await transfer.receiver.acceptIncomingAttachment(transfer.id);
      await _waitForIroh(() {
        unawaited(transfer.sender.pollNow());
        return smtp.row.state == DeliveryState.delivered ||
            smtp.row.state == DeliveryState.read;
      }, reason: 'Missing file completion for owned-copy cleanup');
      expect(transfer.receiver.attachmentBytesFor(transfer.id), transfer.bytes);
    }

    test(
      'signed SMTP handoff reaches one IMAP read before owned cleanup',
      () async {
        final transfer = _TrialTransfer();
        await transfer.start(
          outbox: true,
          trialMailbox: _TrialCarrierInbox.connect,
        );
        await transfer.receiver.enableOwnEmailCarrier(
          mail: 'recipient@chat.test',
          password: 'synthetic',
          imapHost: 'chat.test',
          smtpHost: 'chat.test',
        );
        final smtp = _TrialOutbox(transfer);
        final offer = smtp.descriptor;
        final signature = await CryptoService(
          identityProvider: () => transfer.sender.identity!,
        ).signInstallationBytes(_TrialSignedInbox.signedBytes(transfer, offer));
        expect(await smtp.send(), MailSubmission.accepted);
        expect(smtp.issued, 1);
        expect(smtp.submitted, transfer.api.bytes);
        final folder = _TrialSentFolder(smtp);
        expect(await folder.tryCleanup(), MailCleanupResult.skipped);
        final inbox = _TrialSignedInbox(transfer, smtp.submitted!);
        final renewed = _TrialOutbox(transfer, extend: 100).descriptor;
        await inbox.verify(renewed, signature);
        expect(inbox.stage(renewed), isNull);
        expect(inbox.reads, 0);
        await inbox.verify(offer, signature);
        expect(inbox.stage(offer), isNotNull);
        final sources = transfer.receiver.blockSourcesForTesting(transfer.id)!;
        await transfer.receiver.acceptIncomingAttachment(transfer.id);
        await _waitForIroh(() {
          unawaited(transfer.sender.pollNow());
          return smtp.row.state == DeliveryState.delivered ||
              smtp.row.state == DeliveryState.read;
        }, reason: 'Missing file completion for the signed email object');
        expect(inbox.reads, 1);
        expect(inbox.decodes, 1);
        expect(sources.deliveredBy(const BlockSource.retained('email')), 1);
        expect(transfer.requests, 0);
        expect(
          transfer.receiver.attachmentBytesFor(transfer.id),
          transfer.bytes,
        );
        expect(await smtp.status(), (
          submission: ProviderClaimState.accepted,
          recipientConfirmed: true,
        ));
        expect(await folder.tryCleanup(), MailCleanupResult.deleted);
        expect(folder.deletes, 1);
        expect(folder.sent, {42: 'unrelated message'});
      },
    );

    test(
      'requires actual recipient delivery and an exact local Sent UID',
      () async {
        final folder = await prepare();
        // The local journal already says completed. The recipient has yet
        // to accept the file, so even the read must be withheld.
        expect(await folder.tryCleanup(), MailCleanupResult.skipped);
        expect(folder.reads, 0);
        await confirm(folder);
        final original = folder.owned!;
        folder.owned = null;
        expect(await folder.tryCleanup(), MailCleanupResult.skipped);
        folder.owned = original;
        folder.completed = false;
        expect(await folder.tryCleanup(), MailCleanupResult.skipped);
        folder.completed = true;
        folder.permitted = false;
        expect(await folder.tryCleanup(), MailCleanupResult.skipped);
        folder.permitted = true;
        folder.consent = false;
        expect(await folder.tryCleanup(), MailCleanupResult.skipped);
        folder.consent = true;
        expect(folder.reads, 0);

        final renewed = _TrialSentFolder(
          _TrialOutbox(folder.smtp.transfer, extend: 10),
        );
        expect(await renewed.tryCleanup(), MailCleanupResult.skipped);
        expect(renewed.reads, 0);

        folder.owned = (
          scope: original.scope,
          uid: 42,
          binding: original.binding,
        );
        expect(await folder.tryCleanup(), MailCleanupResult.skipped);
        expect(folder.deletes, 0);
        folder.owned = original;
        expect(await folder.tryCleanup(), MailCleanupResult.deleted);
        expect(folder.deletes, 1);
        expect(folder.sent, {42: 'unrelated message'});
        expect(await folder.tryCleanup(), MailCleanupResult.skipped);
        expect(folder.deletes, 1);
      },
    );

    test(
      'a lost submission reply still needs a fresh grant after restart',
      () async {
        final folder = await prepare(lost: true);
        await confirm(folder);
        final sender = folder.smtp.transfer.sender;
        await sender.flushPendingChanges();
        await sender.initialize(requireUnlock: true);
        final active = _TrialSentFolder(_TrialOutbox(folder.smtp.transfer));
        expect(await active.smtp.status(), (
          submission: ProviderClaimState.uncertain,
          recipientConfirmed: true,
        ));
        active.lostReply = true;
        expect(await active.tryCleanup(), MailCleanupResult.uncertain);
        expect(active.deletes, 1);
        expect(await active.tryCleanup(), MailCleanupResult.skipped);
        expect(active.reads, 1);
        expect(active.deletes, 1);
        active.selection = Object();
        active.lostReply = false;
        expect(await active.tryCleanup(), MailCleanupResult.deleted);
        expect(active.reads, 2);
        expect(active.sent, {42: 'unrelated message'});
      },
    );

    test(
      'pacing cannot outlive ownership, consent, selection or profile',
      () async {
        final initial = await prepare();
        await confirm(initial);
        for (final change in [
          'consent',
          'access',
          'ownership',
          'account',
          'reselect',
          'uidvalidity',
          'cancel',
          'peer refusal',
          'profile',
        ]) {
          final folder = _TrialSentFolder(_TrialOutbox(initial.smtp.transfer));
          final gate = folder.turn = Completer<void>();
          final attempt = folder.begin()!;
          await folder.queued.future.timeout(const Duration(seconds: 5));
          expect(folder.begin(), isNull);
          switch (change) {
            case 'consent':
              folder.consent = false;
            case 'access':
              folder.smtp.consent = false;
            case 'ownership':
              folder.owned = null;
            case 'account':
              folder.incarnation = Object();
            case 'reselect':
              folder.selection = Object();
            case 'uidvalidity':
              folder.scope = (
                accountId: folder.scope.accountId,
                mailbox: folder.scope.mailbox,
                uidValidity: 38,
              );
            case 'cancel':
              attempt.cancel();
            case 'peer refusal':
              final f = folder.smtp.transfer;
              final now = DateTime.now().toUtc().add(
                const Duration(minutes: 1),
              );
              final refusal = ContentRefusals.none.withRefused(
                TransportKind.deltaChat,
                ContentClass.fileSmall,
                true,
              );
              f.sender.applyPeerContentRefusalsForTesting(
                f.recipientId,
                refusal.toJson(),
                sentAt: now,
              );
              f.sender.applyPeerContentRefusalsForTesting(
                f.recipientId,
                ContentRefusals.none.toJson(),
                sentAt: now.add(const Duration(seconds: 1)),
              );
            case 'profile':
              final sender = folder.smtp.transfer.sender;
              await sender.flushPendingChanges();
              await sender.initialize(requireUnlock: true);
          }
          if (change == 'cancel' ||
              change == 'profile' ||
              change == 'peer refusal') {
            expect(
              await attempt.result.timeout(const Duration(seconds: 1)),
              MailCleanupResult.skipped,
              reason: change,
            );
          }
          gate.complete();
          expect(
            await attempt.result,
            MailCleanupResult.skipped,
            reason: change,
          );
          await Future<void>.delayed(Duration.zero);
          expect(folder.lateGrant!(), isFalse, reason: change);
          expect(folder.deletes, 0, reason: change);
          expect(folder.sent.keys, [41, 42], reason: change);
        }
      },
    );
  });
}
