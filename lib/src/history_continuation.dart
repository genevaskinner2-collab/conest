part of 'messenger_controller.dart';

// One slot per existing active request. A retry of that cursor must also
// persist an imported page, even if every row is now a local duplicate.
class _HistoryAsk {
  _HistoryAsk(this.sentAt, this.cursor, this.tries);
  final DateTime sentAt;
  final Object? cursor;
  final int tries;
  Object? dirty;
}

// At most one entry per admitted event in this authenticated bundle. Only the
// last marker on a still-live slot can advance it after a successful write.
class _HistoryAdvance {
  _HistoryAdvance(
    this.chat,
    this.ask,
    this.wait,
    this.cursor,
    this.profile,
    this.prefs,
    this.contact,
  );
  final String chat;
  final _HistoryAsk ask;
  final Timer? wait;
  // Null completes a final page instead of requesting the next one.
  final Map? cursor;
  final Object profile;
  final OwnDeviceSyncPrefs prefs;
  final ContactRecord? contact;
  final marker = Object();
}

// Verify the actual snapshot passed to the vault, after synchronous pruning
// and any injected clock callbacks. Keep no extra snapshot across the await.
class _HistoryWrite {
  _HistoryWrite(VaultSnapshot source)
    : _rows = source.conversations,
      _identity = source.identity;
  List<ConversationRecord>? _rows;
  IdentityRecord? _identity;
  bool captured = false;

  void observe(VaultSnapshot snapshot) {
    captured =
        identical(_rows, snapshot.conversations) &&
        identical(_identity, snapshot.identity);
    _rows = null;
    _identity = null;
  }
}

extension _HistoryContinuation on MessengerController {
  void _advancePersistedHistory(
    String peer,
    _HistoryAdvance page,
    bool Function() currentLink,
  ) {
    final snapshot = _snapshot;
    final now = _now();
    if (!_historySyncPermission.allowed || !currentLink()) return;
    final chat = page.chat;
    final limit = chat == 'saved'
        ? MessengerController._historyMaxSaved
        : MessengerController._historyMaxPerChat;
    if (!identical(snapshot, _snapshot) ||
        !identical(page.profile, _contactApprovalOwner) ||
        !identical(page.prefs, identity?.connectivity.ownDeviceSync) ||
        !identical(_historyAskedAt[peer]?[chat], page.ask) ||
        !identical(page.ask.dirty, page.marker) ||
        !identical(_historyWaits[(peer, chat)], page.wait) ||
        _historyAsked[peer]?.contains(chat) != true ||
        (_historyTaken[chat] ?? 0) >= limit ||
        !_ownSyncAllowsHistory(chat) ||
        (chat != 'saved' &&
            !identical(_contactByDeviceId(chat), page.contact))) {
      return;
    }
    _cancelHistoryWait(peer, chat);
    if (page.cursor == null) {
      _historyAsked[peer]!.remove(chat);
      _historyAskedAt[peer]!.remove(chat);
      _pumpHistory(peer);
      return;
    }
    _askHistory(peer, chat, cursor: page.cursor, sampled: now);
  }
}
