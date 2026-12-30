part of 'messenger_controller.dart';

extension _ConversationMarkRead on MessengerController {
  // A transfer can complete while its bubble is on screen. Delivery state
  // and transport metadata may change without replacing the shown content.
  bool _sameReadRevision(ChatMessage shown, ChatMessage held) =>
      identical(shown, held) ||
      (!held.outbound &&
          MessengerController._isRenderableMessage(held) &&
          held.id == shown.id &&
          held.senderDeviceId == shown.senderDeviceId &&
          held.recipientDeviceId == shown.recipientDeviceId &&
          held.conversationId == shown.conversationId &&
          held.createdAt == shown.createdAt &&
          held.arrivedAt == shown.arrivedAt &&
          held.body == shown.body &&
          held.editedAt == shown.editedAt &&
          held.editClock == shown.editClock &&
          held.attachment?.id == shown.attachment?.id &&
          identical(held.groupFile, shown.groupFile) &&
          held.groupHistoryEventId == shown.groupHistoryEventId);

  // The synchronous lookup releases the conversation before a save waits.
  (ReadBoundary, ChatMessage)? _displayedBoundary(
    String id,
    ChatMessage? shown,
    bool group,
  ) {
    final conversation = group ? _groupConversation(id) : _conversationFor(id);
    final row =
        shown ??
        _chatPreviews
            .ordered(conversation)
            .reversed
            .where((m) => !m.outbound)
            .firstOrNull;
    if (row == null) return null;
    final held = _historyMessage(conversation, row.id);
    final empty = conversation.messages.isEmpty;
    final action = readBoundary(
      inbound: !row.outbound,
      visible: MessengerController._isRenderableMessage(row),
      held: held != null,
      sameRevision: held != null && _sameReadRevision(row, held),
      empty: empty,
      localNotice:
          empty &&
          !group &&
          row.senderDeviceId == id &&
          row.recipientDeviceId == identity?.deviceId &&
          _contactByDeviceId(id) != null,
    );
    return (action, held ?? row);
  }

  Future<void> _markDisplayedRead(
    String id, {
    ChatMessage? shown,
    bool group = false,
    bool fromNotice = false,
  }) async {
    final owner = appModeOwner;
    if (owner == null ||
        _historyInactive ||
        identity == null ||
        (group && (_groupById(id) == null || _groupChatHidden(id)))) {
      return;
    }
    final boundary = _displayedBoundary(id, shown, group);
    if (boundary == null ||
        boundary.$1 == ReadBoundary.ignore ||
        !identical(owner, appModeOwner)) {
      return;
    }
    final noticeId = group ? id : _crypto.conversationIdFor(id);
    if (boundary.$1 == ReadBoundary.mark) {
      final row = boundary.$2;
      await _markConversationReadWhere(
        (chat) => group
            ? chat.kind == ConversationKind.group && chat.id == id
            : chat.kind == ConversationKind.direct && chat.peerDeviceId == id,
        readThroughAt: row.createdAt,
        readThroughMessageId: row.id,
        displayed: row,
      );
      if (_historyInactive || !identical(owner, appModeOwner)) return;
      final live = group ? _groupConversation(id) : _conversationFor(id);
      // A newer arrival, withdrawal or profile change must not let an old
      // save clear a replacement notification.
      final current = _historyMessage(live, row.id);
      final issued = _shownNoticeBoundaries[noticeId];
      if (current == null ||
          !_sameReadRevision(row, current) ||
          (fromNotice && issued != null && issued != row.id) ||
          ((!fromNotice || issued != row.id) &&
              _unreadCountForConversation(live) != 0)) {
        return;
      }
    }
    if (!identical(owner, appModeOwner)) return;
    _shownNoticeBoundaries.remove(noticeId);
    unawaited(
      _platformBridge.dismissMessageNotification(conversationId: noticeId),
    );
  }

  Future<void> _markConversationReadWhere(
    bool Function(ConversationRecord conversation) predicate, {
    DateTime? readThroughAt,
    String? readThroughMessageId,
    ChatMessage? displayed,
    // Read on another of this account's devices, which told the contact.
    bool fromOwnDevice = false,
  }) async {
    final owner = _directInboxOwner;
    final generation = appModeOwner;
    bool current() =>
        !_historyInactive &&
        identical(owner, _directInboxOwner) &&
        (displayed == null || identical(generation, appModeOwner));
    if (!current()) return;
    final now = _now();
    if (!current()) return;
    final source = _snapshot.conversations;
    final index = source.indexWhere(predicate);
    if (index < 0) return;
    final conversation = source[index];
    final selection = _selectReadPrefix(
      conversation,
      now,
      readThroughAt,
      readThroughMessageId,
      displayed,
      fromOwnDevice,
    );
    final mark = selection.mark;
    if (mark == null ||
        !current() ||
        !identical(source, _snapshot.conversations)) {
      return;
    }
    final conversations = List<ConversationRecord>.of(source);
    conversations[index] = conversation.copyWith(
      lastReadAt: DateTime.fromMicrosecondsSinceEpoch(mark, isUtc: true),
    );
    _snapshot = _snapshot.copyWith(conversations: conversations);
    _markConversationMutationForBatch();
    // Seal the whole set before yielding to a vault save. Each network
    // send still checks live delivery authority at handoff.
    try {
      final through = selection.through;
      if (current() && !fromOwnDevice && through != null) {
        _queueReadPrefix(conversation, selection.newest, through, now, current);
      }
    } catch (error) {
      if (current()) recordError('receipt', 'Read receipts not sent: $error');
    }
    if (!current()) return;
    try {
      await _saveSnapshotSilently(debounce: true);
    } catch (error) {
      if (current()) recordError('vault', 'Read marks not saved: $error');
    }
  }

  ReadSelection<ChatMessage> _selectReadPrefix(
    ConversationRecord conversation,
    DateTime now,
    DateTime? readThroughAt,
    String? readThroughMessageId,
    ChatMessage? displayed,
    bool fromOwnDevice,
  ) {
    final rows = conversation.messages;
    final group = conversation.kind == ConversationKind.group;
    final target = readThroughMessageId == null
        ? -1
        : _historyIds.indexOf(
            rows,
            readThroughMessageId,
            immutable: _hasImmutableHistory(conversation),
          );
    if (displayed != null &&
        (target < 0 || !identical(displayed, rows[target]))) {
      return (mark: null, newest: <String, ChatMessage>{}, through: null);
    }
    bool unreadable(ChatMessage row) =>
        row.outbound ||
        row.legacyTransferControl ||
        (displayed != null && !MessengerController._isRenderableMessage(row));
    final unrestricted = readThroughMessageId == null && readThroughAt == null;
    final receipts =
        !fromOwnDevice && conversation.kind != ConversationKind.lanLobby;
    ReadSelection<ChatMessage> orderedPrefix(
      List<ChatMessage> ordered,
      int through,
    ) => selectOrderedRead(
      ordered,
      length: through < 0 ? ordered.length : through + 1,
      previous: conversation.lastReadAt?.microsecondsSinceEpoch,
      now: now.microsecondsSinceEpoch,
      throughAt: through < 0 ? readThroughAt?.microsecondsSinceEpoch : null,
      unrestricted: unrestricted,
      receipts: receipts,
      facts: (row) => (
        created: row.createdAt.microsecondsSinceEpoch,
        arrival: unreadable(row) ? null : row.arrivedAt.microsecondsSinceEpoch,
        sender: row.senderDeviceId,
      ),
    );
    // Linked timestamp-only reads need a local maximum, independent of
    // storage order. An unrestricted lobby read has no receipt recipients.
    if (!receipts && target < 0) return orderedPrefix(rows, -1);
    if (target >= 0 || unrestricted) {
      bool journal(ChatMessage item) =>
          group &&
          item.groupHistoryLamport != null &&
          item.groupHistoryAuthorDeviceId != null &&
          item.groupHistorySequence != null &&
          item.groupHistoryEventId != null;
      int key(ChatMessage item, bool ordered) => ordered
          ? item.groupHistoryLamport!
          : item.createdAt.microsecondsSinceEpoch;
      final selected = selectRead<ChatMessage>(
        rows,
        previous: conversation.lastReadAt?.microsecondsSinceEpoch,
        now: now.microsecondsSinceEpoch,
        throughKey: target < 0
            ? null
            : key(rows[target], journal(rows[target])),
        facts: (message) {
          final ordered = journal(message);
          return (
            key: key(message, ordered),
            arrival: unreadable(message)
                ? null
                : message.arrivedAt.microsecondsSinceEpoch,
            sender: message.senderDeviceId,
            journal: ordered,
            target: message.id == readThroughMessageId,
          );
        },
      );
      if (selected != null) return selected;
    }

    // Older builds and mixed or tied timelines need the full comparator.
    final ordered = displayed != null
        ? _chatPreviews.ordered(conversation)
        : conversation.kind == ConversationKind.group
        ? (List<ChatMessage>.from(conversation.messages)
            ..sort(MessengerController._compareGroupTimelineMessages))
        : (List<ChatMessage>.from(conversation.messages)
            ..sort((left, right) => left.createdAt.compareTo(right.createdAt)));
    final through = displayed != null
        ? ordered.indexWhere((message) => identical(displayed, message))
        : readThroughMessageId == null
        ? -1
        : ordered.indexWhere((message) => message.id == readThroughMessageId);
    if (displayed != null && through < 0) {
      return (mark: null, newest: <String, ChatMessage>{}, through: null);
    }
    return orderedPrefix(ordered, through);
  }

  void _queueReadPrefix(
    ConversationRecord conversation,
    Map<String, ChatMessage> newestBySender,
    ChatMessage readThrough,
    DateTime now,
    bool Function() current,
  ) {
    if (!current()) return;
    final grouped = conversation.kind == ConversationKind.group;
    final GroupRecord? group;
    final ContactRecord? primary;
    if (grouped) {
      group = _groupById(conversation.id);
      // A device showing this group through another device of the same
      // account does not write to its members.
      if (group == null || !group.hasActiveMember(identity!.deviceId)) return;
      primary = null;
    } else {
      if (conversation.kind != ConversationKind.direct) return;
      if (conversation.peerDeviceId != identity?.deviceId) {
        _syncToOwnDevices({
          'type': 'read',
          'chat': conversation.peerDeviceId,
          'at': readThrough.createdAt.toUtc().toIso8601String(),
          // Clocks can differ. The message itself is what both hold.
          'id': readThrough.id,
        });
      }
      if (!current()) return;
      group = null;
      primary = contactByDeviceId(conversation.peerDeviceId);
      if (primary == null) return;
    }
    // A debug vault must not suppress peer receipts in release builds.
    if (kDebugMode && _requireIdentity().suppressReadReceipts) return;
    final source = _snapshot;
    final recipients = <ReadRecipient>[];
    for (final MapEntry(key: device, value: message)
        in newestBySender.entries) {
      final sender = group == null
          ? contactByDeviceId(device)
          : _groupMemberContact(group, device, lookup: contactByDeviceId);
      recipients.add((
        device: device,
        message: message.id,
        chat: message.conversationId,
        known: sender != null && sender.deviceId == device,
        primary: primary != null && device == primary.deviceId,
        linked:
            primary != null &&
            sender?.accountAnchorDeviceId == primary.deviceId,
      ));
    }
    final pending = source.pendingAckDeliveries;
    final plan = planReadQueue(
      recipients,
      pending,
      conversation: conversation.id,
      group: grouped,
      read: (entry) => entry.kind == PendingAckKind.read
          ? (
              device: entry.targetDeviceId,
              message: entry.acknowledgedMessageId,
              chat: entry.conversationId,
            )
          : null,
    );
    if (plan.append.isEmpty || !current() || !identical(source, _snapshot)) {
      return;
    }
    final additions = [
      for (final item in plan.append)
        PendingAckDelivery(
          targetDeviceId: recipients[item.slot].device,
          acknowledgedMessageId: recipients[item.slot].message,
          conversationId: item.sourceChat
              ? recipients[item.slot].chat
              : conversation.id,
          kind: PendingAckKind.read,
          lastAttemptedAt: now,
          attempts: 1,
        ),
    ];
    // Replace every exact duplicate in one pass. Older delivery and read
    // obligations remain live until the corresponding receipt succeeds.
    final kept = pending.length - plan.retire.length;
    final queued = List<PendingAckDelivery>.filled(
      kept + additions.length,
      additions.first,
    );
    if (plan.retire.isEmpty) {
      queued.setRange(0, kept, pending);
    } else {
      var cursor = 0;
      for (var i = 0; i < pending.length; i++) {
        if (cursor < plan.retire.length && plan.retire[cursor] == i) {
          _invalidateSyncEntry(pending[i]);
          cursor++;
        } else {
          queued[i - cursor] = pending[i];
        }
      }
    }
    queued.setAll(kept, additions);
    _snapshot = source.copyWith(pendingAckDeliveries: queued);
    ActivityCounters.instance.noteRebuild('readReceiptBatch');
    readReceiptsSent += additions.length;
    // Publish before the first send can start. The dispatch worker
    // rechecks the current identity, contact and membership at handoff.
    for (final (i, entry) in additions.indexed) {
      if (!current()) return;
      _observeReceipt(entry, preexisting: plan.append[i].replacing);
      if (!current()) return;
      _scheduleReceiptSend(entry.targetDeviceId, entry.conversationId);
    }
  }
}
