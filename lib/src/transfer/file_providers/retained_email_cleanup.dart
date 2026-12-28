part of '../../messenger_controller.dart';

/// Local trial port only. No live mailbox adapter is installed. The trial
/// associates accountId with the canonical local mail address. UIDVALIDITY,
/// the selected folder and the selection nonce are independently required.
abstract interface class RetainedSentMailbox implements SentCopyMailbox {
  Object get incarnation;
}

/// One explicit request. Cancelling never recalls an already issued command.
/// The mailbox owner remains responsible for settling that command.
final class RetainedCleanupAttempt {
  RetainedCleanupAttempt._(this._peerId, this._size);

  final String _peerId;
  final int _size;

  late final Future<MailCleanupResult> result;
  final _stop = Completer<void>();
  EmailCleanup? _active;

  void cancel() {
    if (_stop.isCompleted) return;
    _stop.complete();
    _active?.cancel();
  }
}

/// The local outbox has to prove an exact sent copy even if delivery was
/// over another source. A provider acceptance cannot satisfy either check.
final class _RetainedSentJournal implements SentCopyJournal {
  _RetainedSentJournal(this.owner, this.copy, this.current);

  final SentCopyJournal owner;
  final SentCopy copy;
  final bool Function() current;

  @override
  SentCopy? ownedCopy(String binding) =>
      binding == copy.binding && owner.ownedCopy(binding) == copy ? copy : null;

  @override
  bool hasAuthenticatedCompletion(String binding) =>
      binding == copy.binding && owner.hasAuthenticatedCompletion(binding);

  @override
  bool permitsCleanup(SentCopy candidate) =>
      copy == candidate &&
      owner.permitsCleanup(copy) &&
      owner.ownedCopy(copy.binding) == copy &&
      owner.hasAuthenticatedCompletion(copy.binding) &&
      current();
}

extension RetainedEmailCleanupController on MessengerController {
  static final _cleaning = Expando<RetainedCleanupAttempt>();
  static final _awaitingReselect = Expando<Object>();

  void _retireRetainedCleanup() => _cleaning[this]?.cancel();

  /// Explicitly reconcile one locally owned Sent UID. No automatic sweep,
  /// no retry and no user-facing route. The two ports are local trial fakes.
  /// Only the ordinary, verified direct file row supplies recipient delivery.
  RetainedCleanupAttempt? cleanupRetainedEmail({
    required String messageId,
    required ProviderDescriptor descriptor,
    required ProviderAccess access,
    required SentCopyJournal journal,
    required RetainedSentMailbox mailbox,
    required bool Function() consent,
  }) {
    if (!_vaultStore.enableProviderReservationTrial ||
        _cleaning[this] != null) {
      return null;
    }
    final channel = _retainedEmailAccount;
    final target = _retainedMail(messageId, descriptor);
    if (channel == null || target == null) return null;
    final generation = _contactApprovalGeneration;
    final claims = _vaultStore.providerReservationsFor(
      identity!,
      target.mailbox,
    );
    final window = ProviderCoordinator.plan(
      sealedBytes: descriptor.length,
      remainingMs: descriptor.expiresAtMs - _now().millisecondsSinceEpoch,
    );
    if (claims == null || window == null) return null;
    final attempt = _cleaning[this] = RetainedCleanupAttempt._(
      descriptor.recipientId,
      target.message.attachment!.sizeBytes,
    );
    final address = target.mailbox;
    final scope = target.scope;
    Future<MailCleanupResult> run() async {
      final deadline = Duration(milliseconds: window.timeoutMs);
      final timer = Timer(deadline, attempt.cancel);
      try {
        final selection = mailbox.selection;
        final selected = mailbox.scope;
        if (selected.accountId != address ||
            selected.mailbox.isEmpty ||
            selected.mailbox.length > 1024 ||
            identical(_awaitingReselect[channel], selection)) {
          return MailCleanupResult.skipped;
        }
        bool current() {
          if (attempt._stop.isCompleted ||
              !consent() ||
              access.recipientId != descriptor.recipientId ||
              !access.authenticates(descriptor) ||
              !access.allowsRetention(descriptor) ||
              !identical(channel, mailbox.incarnation) ||
              !identical(selection, mailbox.selection) ||
              selected != mailbox.scope ||
              !identical(channel, _retainedEmailAccount) ||
              !identical(generation, _contactApprovalGeneration) ||
              !identical(attempt, _cleaning[this]) ||
              !claims.currentFor(address) ||
              channel.config.mail != address) {
            return false;
          }
          final live = _retainedMail(messageId, descriptor);
          return live != null &&
              live.scope == scope &&
              live.mailbox == address &&
              (live.message.state == DeliveryState.delivered ||
                  live.message.state == DeliveryState.read) &&
              !attempt._stop.isCompleted;
        }

        if (!current()) return MailCleanupResult.skipped;
        final binding = descriptor.binding;
        final copy = journal.ownedCopy(binding);
        if (copy == null || copy.binding != binding || copy.scope != selected) {
          return MailCleanupResult.skipped;
        }
        final owner = _RetainedSentJournal(journal, copy, current);
        if (!owner.permitsCleanup(copy)) return MailCleanupResult.skipped;
        final verified = await Future.any<bool>([
          retainedEmailDelivery(
            messageId: messageId,
            descriptor: descriptor,
            access: access,
          ).then((value) => value?.recipientConfirmed == true),
          attempt._stop.future.then((_) => false),
        ]);
        if (!verified || !current()) return MailCleanupResult.skipped;
        final active = attempt._active = EmailCleanup(binding, owner, mailbox);
        final result = await active.tryDelete();
        if (result == MailCleanupResult.uncertain) {
          _awaitingReselect[channel] = selection;
        }
        return result;
      } catch (_) {
        // EmailCleanup itself reports uncertain on errors after dispatch.
        return MailCleanupResult.skipped;
      } finally {
        timer.cancel();
        attempt._active = null;
        if (identical(attempt, _cleaning[this])) _cleaning[this] = null;
      }
    }

    attempt.result = run();
    return attempt;
  }
}
