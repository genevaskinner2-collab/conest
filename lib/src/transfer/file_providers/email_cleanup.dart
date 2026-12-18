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

  /// Read-only verification of the exact UID and authenticated object.
  Future<bool> matches(SentCopy copy);

  /// Recheck scope at dispatch on the same selected mailbox. Refuse on
  /// reconnect or if UID-specific expunge is unavailable. Never expunge all.
  Future<bool> deleteExact(SentCopy copy);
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

  bool _authorized(SentCopy copy) =>
      !_stopped &&
      copy.binding == _binding &&
      copy.scope == _mailbox.scope &&
      _journal.ownedCopy(_binding) == copy &&
      _journal.hasAuthenticatedCompletion(_binding);

  Future<bool> tryDelete() async {
    if (_busy || _stopped) return false;
    _busy = true;
    try {
      final copy = _journal.ownedCopy(_binding);
      if (copy == null ||
          _binding.trim().isEmpty ||
          copy.scope.accountId.trim().isEmpty ||
          copy.scope.mailbox.trim().isEmpty ||
          !_validUid(copy.uid) ||
          !_validUid(copy.scope.uidValidity) ||
          !_authorized(copy)) {
        return false;
      }
      if (!await _mailbox.matches(copy) || !_authorized(copy)) return false;
      final deleted = await _mailbox.deleteExact(copy);
      if (deleted) _stopped = true;
      return deleted;
    } finally {
      _busy = false;
    }
  }

  static bool _validUid(int value) => value > 0 && value <= 0xffffffff;
}
