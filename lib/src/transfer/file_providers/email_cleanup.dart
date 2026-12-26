typedef MailScope = ({String accountId, String mailbox, int uidValidity});
typedef SentCopy = ({MailScope scope, int uid, String binding});

/// Trusted local outbox. SMTP acceptance alone supplies no IMAP UID.
/// Record only a locally sent copy independently correlated with the signed
/// object. Never recover ownership from peer input or message headers.
abstract interface class SentCopyJournal {
  SentCopy? ownedCopy(String binding);

  /// Require verified recipient completion for the full descriptor binding.
  /// A local fetch receipt or SMTP delivery status is insufficient.
  bool hasAuthenticatedCompletion(String binding);

  /// Independent current consent and authority for this exact owned copy.
  /// All journal checks are synchronous, read-only and fail closed.
  bool permitsCleanup(SentCopy copy);
}

abstract interface class SentCopyMailbox {
  MailScope get scope;

  /// Stable per selection. Replace on reconnect or reselect, even when
  /// the account, mailbox and UIDVALIDITY have not changed.
  Object get selection;

  /// Read-only verification of the exact UID and authenticated object.
  Future<bool> matches(SentCopy copy);

  /// Serialize competing attempts. Recheck the selected UID and object after
  /// any queue wait. Require [authorize] immediately before issuing
  /// the command, without yielding. Refuse if UID-specific expunge is
  /// unavailable. Never expunge all or retry a command automatically.
  /// After an uncertain handoff require fresh selection and verification
  /// before any later external attempt, even from a new cleanup object.
  /// Return true only for confirmed deletion of that exact object.
  Future<bool> deleteExact(SentCopy copy, {required bool Function() authorize});
}

enum MailCleanupResult { skipped, deleted, uncertain }

/// One disabled cleanup attempt sequence per signed object. No scheduler
/// hookup. After restart, require fresh evidence from both ports.
final class EmailCleanup {
  EmailCleanup(this._binding, this._journal, this._mailbox);

  final String _binding;
  final SentCopyJournal _journal;
  final SentCopyMailbox _mailbox;
  bool _busy = false;
  bool _stopped = false;

  /// Stops future dispatch. An already issued delete cannot be recalled.
  void cancel() => _stopped = true;

  bool _authorized(SentCopy copy, Object selection) =>
      !_stopped &&
      copy.binding == _binding &&
      _journal.ownedCopy(_binding) == copy &&
      _journal.hasAuthenticatedCompletion(_binding) &&
      _journal.permitsCleanup(copy) &&
      copy.scope == _mailbox.scope &&
      identical(selection, _mailbox.selection) &&
      !_stopped;

  /// The binding must come from the full authenticated provider descriptor.
  /// Its shape alone grants no permission. A consumed grant retires this
  /// instance even if the command fails or its reply is lost.
  Future<MailCleanupResult> tryDelete() async {
    if (_busy ||
        _stopped ||
        _binding.length != 64 ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(_binding)) {
      return MailCleanupResult.skipped;
    }
    _busy = true;
    var pending = true;
    var granted = false;
    try {
      final selection = _mailbox.selection;
      final copy = _journal.ownedCopy(_binding);
      if (copy == null ||
          copy.scope.accountId.trim().isEmpty ||
          copy.scope.mailbox.trim().isEmpty ||
          !_validUid(copy.uid) ||
          !_validUid(copy.scope.uidValidity) ||
          !_authorized(copy, selection)) {
        return MailCleanupResult.skipped;
      }
      if (!await _mailbox.matches(copy) || !_authorized(copy, selection)) {
        return MailCleanupResult.skipped;
      }
      final deleted = await _mailbox.deleteExact(
        copy,
        authorize: () {
          if (!pending) return false;
          pending = false;
          if (!_authorized(copy, selection)) return false;
          granted = true;
          _stopped = true;
          return true;
        },
      );
      if (!granted) return MailCleanupResult.skipped;
      return deleted ? MailCleanupResult.deleted : MailCleanupResult.uncertain;
    } catch (_) {
      if (granted) return MailCleanupResult.uncertain;
      rethrow;
    } finally {
      pending = false;
      _busy = false;
    }
  }

  static bool _validUid(int value) => value > 0 && value <= 0xffffffff;
}
