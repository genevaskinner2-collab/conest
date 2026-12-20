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
}

abstract interface class SentCopyMailbox {
  MailScope get scope;

  /// Stable per selection. Replace on reconnect or reselect, even when
  /// the account, mailbox and UIDVALIDITY have not changed.
  Object get selection;

  /// Read-only verification of the exact UID and authenticated object.
  Future<bool> matches(SentCopy copy);

  /// After any queue wait, require [authorize] immediately before issuing
  /// the command, without yielding. Refuse if UID-specific expunge is
  /// unavailable. Never expunge all or retry a command automatically.
  Future<bool> deleteExact(SentCopy copy, {required bool Function() authorize});
}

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
      copy.scope == _mailbox.scope &&
      identical(selection, _mailbox.selection) &&
      !_stopped;

  Future<bool> tryDelete() async {
    if (_busy || _stopped) return false;
    _busy = true;
    var pending = true;
    try {
      final selection = _mailbox.selection;
      final copy = _journal.ownedCopy(_binding);
      if (copy == null ||
          _binding.trim().isEmpty ||
          copy.scope.accountId.trim().isEmpty ||
          copy.scope.mailbox.trim().isEmpty ||
          !_validUid(copy.uid) ||
          !_validUid(copy.scope.uidValidity) ||
          !_authorized(copy, selection)) {
        return false;
      }
      if (!await _mailbox.matches(copy) || !_authorized(copy, selection)) {
        return false;
      }
      // A mailbox success alone cannot establish dispatch authorization.
      var approved = false;
      final deleted = await _mailbox.deleteExact(
        copy,
        authorize: () {
          if (!pending) return false;
          pending = false;
          approved = _authorized(copy, selection);
          return approved;
        },
      );
      if (!deleted || !approved) return false;
      _stopped = true;
      return true;
    } finally {
      pending = false;
      _busy = false;
    }
  }

  static bool _validUid(int value) => value > 0 && value <= 0xffffffff;
}
