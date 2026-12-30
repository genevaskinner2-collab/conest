import 'conversation_receipts.dart';

export 'conversation_lobby_wire.dart'
    show LobbyPhase, lobbyAccept, lobbyJson, lobbyPayloadLimit;
export 'conversation_compose_plan.dart'
    show ComposeAction, ComposeStep, composeAction;
export 'conversation_timeline.dart' show HistoryTimeline;
export 'conversation_import.dart' show HistoryImport;
export 'conversation_join_plan.dart'
    show JoinDevice, joinDevice, deletionOriginBinding, retainDeletionOrigin;
export 'conversation_clock.dart'
    show ReadClock, adjustReadClock, LegacyTransfer, legacyControl,
        suppressLegacyControl, restoreConversationRows;
export 'conversation_deletion_plan.dart' show DirectDeletion, planDirectDeletion;
export 'conversation_group_projection.dart'
    show LiveGroupAction, planLiveGroupCopy, VerifiedGroupOrder;
export 'conversation_mutation.dart' show HistoryMutation, HistoryChange, HistoryArrival, SeenLedger;
export 'conversation_plain_matrix.dart' show PlainMatrixAction, PlainMatrixStage, plainMatrixAction;
export 'conversation_album_plan.dart' show AlbumRoute, AlbumAction, albumClaim, albumActions;
export 'conversation_attachment_cancel_plan.dart'
    show CanceledParent, canceledParent, canceledParentClaim;
export 'conversation_attachment_manual_plan.dart'
    show ManualFileAction, ManualFileStep, manualFileAction;
export 'conversation_attachment_restore_plan.dart'
    show PartialAction, PartialObservation, partialAction;
export 'conversation_attachment_send_plan.dart'
    show SendFileAction, SendFileStep, sendFileAction;
export 'conversation_attachment_journal_plan.dart'
    show JournalAction, JournalPlan, journalClaim, settleJournal;
export 'conversation_attachment_live_plan.dart'
    show LiveFileAction, LiveFileStep, liveFileAction;
export 'conversation_read.dart'
    show ReadSelection, selectRead, ReadBoundary, readBoundary;
export 'conversation_ordered_read.dart' show selectOrderedRead;
export 'conversation_reaction.dart'
    show ReactionAction, reactionChange, PendingReactions;
export 'conversation_revision.dart' show BodyRevision;
export 'conversation_admission.dart'
    show
        ReceiptAction,
        admitReceipt,
        receiptTargets,
        ReceiptDelivery,
        DeliveredFact,
        deliveredBatch;
export 'conversation_receipts.dart'
    show
        ReceiptState,
        ReceiptScope,
        receiptScope,
        conversationTransition,
        aggregateConversation,
        selectReceiptReads;
export 'conversation_preview.dart'
    show ConversationFact, ConversationOrder, projectConversation, advanceConversation;

/// An index over the controller's immutable lists. Lookups return ordinals
/// into the supplied list, never a message retained from an older snapshot.
/// A mutable list (including a view over a caller's list) must always scan.
final class HistoryIndex<T extends Object> {
  HistoryIndex(this._id);

  static const _minRows = 64;
  static const _maxHistories = 8;
  static const _maxEntries = 131072;
  static const _step = 512;

  final String Function(T) _id;
  final _owners = <WeakReference<List<T>>>[];
  Expando<_FirstRows> _tables = Expando();

  void clear() {
    _owners.clear();
    _tables = Expando();
  }

  void _track(List<T> rows, _FirstRows table) {
    _tables[rows] = table;
    _owners.add(WeakReference(rows));
    // Account for future growth up to each list's full length. The only
    // active history may itself exceed the cap, enforced again on insertion.
    var total = 0;
    var count = 0;
    for (var i = _owners.length - 1; i >= 0; i--) {
      final owner = _owners[i].target;
      if (owner == null || _tables[owner] == null) {
        _owners.removeAt(i);
      } else if (count >= _maxHistories ||
          (count != 0 && total + owner.length > _maxEntries)) {
        _tables[owner] = null;
        _owners.removeAt(i);
      } else {
        total += owner.length;
        count++;
      }
    }
  }

  int indexOf(List<T> rows, String id, {required bool immutable}) {
    if (!immutable || rows.length < _minRows) {
      for (var i = 0; i < rows.length; i++) {
        if (_id(rows[i]) == id) return i;
      }
      return -1;
    }
    var table = _tables[rows];
    if (table == null) {
      table = _FirstRows();
      _track(rows, table);
    }
    final cached = table.first[id];
    if (cached != null) return cached;
    // Admission, publication and the history writer can ask for the same
    // absent ID. A proved append preserves the checked prefix, even when
    // the ordinal index is still cold or the list exceeds its budget.
    final checked = table.absent == id ? table.checked : 0;
    if (checked == rows.length) return -1;
    // Large histories can exceed the index budget. A repeated lookup of
    // their newest message should still avoid another full scan.
    if (table.last >= 0 && _id(rows[table.last]) == id) return table.last;

    // Warm a small prefix first. Sustained distinct lookups justify a
    // larger, still bounded step. A hit beyond the prefix is usable at once.
    final step = table.through < 4 * _step ? _step : 16 * _step;
    final end = checked > table.through
        ? table.through
        : (table.through + step).clamp(0, rows.length);
    while (table.through < end && table.first.length < _maxEntries) {
      final i = table.through++;
      final key = _id(rows[i]);
      table.record(key, i);
      if (key == id) return i;
    }
    final start = checked > table.through ? checked : table.through;
    for (var i = start; i < rows.length; i++) {
      final key = _id(rows[i]);
      if (key != id) continue;
      if (table.first.length < _maxEntries) {
        table.first[key] = i;
      } else {
        table.last = i;
      }
      return i;
    }
    // Keep just one bounded miss. On nearly indexed lists the next small
    // pass can finish warming the table instead.
    if (rows.length - table.through >= _step && id.length <= 160) {
      table.absent = id;
      table.checked = rows.length;
    }
    return -1;
  }

  /// True only when this exact immutable source has a complete table.
  /// A first match beyond the indexed prefix cannot prove uniqueness.
  /// This check never reads a row, allocates a table or warms a prefix.
  bool hasCompleteOrdinals(List<T> rows) =>
      rows.length >= _minRows &&
      rows.length <= _maxEntries &&
      _tables[rows]?.through == rows.length;

  /// Returns a unique ordinal, -1 if absent, or null if an ordinary scan
  /// is required. Complete the same bounded prefix used for first matches.
  /// A tail hit recorded before this pass is not a second occurrence.
  int? uniqueOrdinal(List<T> rows, String id, {required bool immutable}) {
    if (!immutable || rows.length < _minRows || rows.length > _maxEntries) {
      return null;
    }
    var table = _tables[rows];
    if (table == null) {
      table = _FirstRows();
      _track(rows, table);
    }
    while (table.through < rows.length) {
      final i = table.through++;
      table.record(_id(rows[i]), i);
    }
    if (table.duplicates?.contains(id) == true) return null;
    return table.first[id] ?? -1;
  }

  /// Resolve the entire receipt against the same immutable snapshot.
  /// Small and oversized histories use one pass over the requested IDs.
  /// An ambiguous ID needs the existing duplicate-aware update path.
  Map<String, int>? uniqueOrdinals(
    List<T> rows,
    Iterable<String> ids, {
    required bool immutable,
  }) {
    if (!immutable) return null;
    final slots = {for (final id in ids) id: -1};
    if (rows.length >= _minRows && rows.length <= _maxEntries) {
      for (final id in slots.keys) {
        final index = uniqueOrdinal(rows, id, immutable: true);
        if (index == null) return null;
        slots[id] = index;
      }
    } else {
      for (var i = 0; i < rows.length; i++) {
        final key = _id(rows[i]);
        final prior = slots[key];
        if (prior == null) continue;
        if (prior != -1) return null;
        slots[key] = i;
      }
    }
    return slots;
  }

  /// Delivery metadata alone changed. All IDs and ordinals are preserved.
  /// Detach the prior owner before an append can extend this table.
  void receipted(List<T> previous, List<T> next) {
    if (previous.length == next.length) _transfer(previous, next);
  }

  /// The controller has proved a pure append into its new immutable list.
  /// Detach the old table so rolling the snapshot back cannot see new ids.
  void appended(List<T> previous, List<T> next, {int count = 1}) {
    if (count > 0 && next.length == previous.length + count) {
      _transfer(previous, next);
    }
  }

  void _transfer(List<T> previous, List<T> next) {
    final table = _tables[previous];
    if (table == null) return;
    _tables[previous] = null;
    _track(next, table);
  }
}

final class _FirstRows {
  final first = <String, int>{};
  Set<String>? duplicates;

  void record(String key, int index) {
    final prior = first[key] ??= index;
    if (prior != index) (duplicates ??= <String>{}).add(key);
  }

  int through = 0;
  int last = -1;
  String? absent;
  int checked = 0;
}

/// One pair of integer totals per live immutable list. Delivery changes
/// replace that list. Unrelated receipts, profile settings and poll timer
/// reschedules need no further history scan.
final class HistoryDeliveryCounts<T extends Object> {
  HistoryDeliveryCounts({
    required this.pending,
    required this.awaiting,
    this.encode,
  });

  /// Optional native delivery facts. The callbacks retain compatibility
  /// with deployments without the receipt symbols.
  final int Function(T)? encode;

  final bool Function(T) pending;
  final bool Function(T) awaiting;
  Expando<({int pending, int awaiting})> _counts = Expando();

  void clear() => _counts = Expando();

  /// A completed direct chat can skip rebuilding its retry index. Never
  /// perform a speculative scan when the delivery counters are cold.
  bool knownSettled(List<T> rows) => _counts[rows]?.awaiting == 0;

  /// Carry a warm count across an exact append by visiting only its page.
  void appendedBatch(List<T> previous, List<T> next, List<T> page) {
    final old = _counts[previous];
    if (old == null ||
        page.isEmpty ||
        previous.length + page.length != next.length) {
      return;
    }
    final added = forRows(page, immutable: false);
    _counts[next] = (
      pending: old.pending + added.pending,
      awaiting: old.awaiting + added.awaiting,
    );
  }

  ({int pending, int awaiting}) forRows(
    List<T> rows, {
    required bool immutable,
  }) {
    if (rows.isEmpty) return (pending: 0, awaiting: 0);
    if (immutable) {
      final known = _counts[rows];
      if (known != null) return known;
    }
    final facts = encode;
    final result =
        (facts == null ? null : countConversationDelivery(rows, facts)) ??
        _scan(rows);
    if (immutable) _counts[rows] = result;
    return result;
  }

  DeliveryTotals _scan(List<T> rows) {
    var pendingCount = 0;
    var awaitingCount = 0;
    for (final row in rows) {
      if (pending(row)) pendingCount++;
      if (awaiting(row)) awaitingCount++;
    }
    return (pending: pendingCount, awaiting: awaitingCount);
  }

  /// The owner removed one row and appended its replacement, or appended
  /// a new row. Duplicate-id cleanup can remove more than one, so rescan
  /// that case. Restored snapshots retain their own counters.
  void upserted(List<T> previous, List<T> next, int found) {
    if (next.isEmpty ||
        found < -1 ||
        found >= previous.length ||
        next.length != previous.length + (found < 0 ? 1 : 0)) {
      return;
    }
    final known = _counts[previous];
    if (known == null) return;
    _counts[next] = _change(
      known,
      next.length,
      found < 0 ? null : previous[found],
      next.last,
    );
  }

  /// Carry counts across a single in-place ordinal replacement.
  void replaced(List<T> previous, List<T> next, int index) {
    if (index < 0 ||
        index >= previous.length ||
        previous.length != next.length) {
      return;
    }
    final known = _counts[previous];
    if (known == null) return;
    _counts[next] = _change(known, next.length, previous[index], next[index]);
  }

  /// The same ordinal map that published the new immutable pages supplies
  /// the delta. Its keys are unique, even for multiple changes in one page.
  void replacedMany(List<T> previous, List<T> next, Map<int, T> changes) {
    var counts = _counts[previous];
    if (counts == null || previous.length != next.length) return;
    for (final entry in changes.entries) {
      final index = entry.key;
      if (index < 0 ||
          index >= next.length ||
          !identical(next[index], entry.value)) {
        return;
      }
      counts = _change(counts!, next.length, previous[index], entry.value);
    }
    _counts[next] = counts;
  }

  DeliveryTotals _change(
    DeliveryTotals before,
    int length,
    T? removed,
    T added,
  ) {
    final facts = encode;
    if (facts != null) {
      final result = changeConversationDelivery(
        before,
        length,
        removed,
        added,
        facts,
      );
      if (result != null) return result;
    }
    return (
      pending:
          before.pending +
          (pending(added) ? 1 : 0) -
          (removed != null && pending(removed) ? 1 : 0),
      awaiting:
          before.awaiting +
          (awaiting(added) ? 1 : 0) -
          (removed != null && awaiting(removed) ? 1 : 0),
    );
  }
}

/// One completed local search in the open dialog. Only row numbers survive
/// between queries. The caller supplies the identity of the immutable source
/// that determines the entire ordered, visible timeline.
final class HistoryRefinement {
  static const maxMatches = 4096;
  WeakReference<List<Object>>? _source;
  List<String> _terms = const [];
  List<int>? _matches;

  void clear() {
    _source = null;
    _terms = const [];
    _matches = null;
  }

  bool sameSource(List<Object>? source) =>
      source != null && identical(source, _source?.target);

  List<int>? candidates(List<Object>? source, List<String> terms) {
    if (!sameSource(source)) return null;
    // Search is the conjunction of case-folded substring checks. Every
    // previous term must be implied by at least one current term.
    for (final old in _terms) {
      if (!terms.any((term) => term.contains(old))) return null;
    }
    return _matches;
  }

  void remember(List<Object>? source, List<String> terms, List<int>? matches) {
    if (source == null ||
        terms.isEmpty ||
        matches == null ||
        matches.length > maxMatches) {
      clear();
      return;
    }
    _source = WeakReference(source);
    _terms = List.unmodifiable(terms);
    _matches = List.unmodifiable(matches);
  }
}
