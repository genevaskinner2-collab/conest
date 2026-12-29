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
    if (target >= 0 ||
        (readThroughMessageId == null && readThroughAt == null)) {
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
    final readUpTo = through != -1
        ? ordered.take(through + 1)
        : readThroughAt != null
        ? ordered.where((message) => !message.createdAt.isAfter(readThroughAt))
        : ordered;
    final currentReadAt = conversation.lastReadAt;
    final newest = <String, ChatMessage>{};
    ChatMessage? last;
    var at = readThroughMessageId == null && readThroughAt == null ? now : null;
    for (final message in readUpTo) {
      if (unreadable(message) ||
          (currentReadAt != null &&
              !message.arrivedAt.isAfter(currentReadAt))) {
        continue;
      }
      last = message;
      newest[message.senderDeviceId] = message;
      if (at == null || message.arrivedAt.isAfter(at)) at = message.arrivedAt;
    }
    if (at != null && at.isAfter(now)) at = now;
    if (at != null && currentReadAt != null && !at.isAfter(currentReadAt)) {
      at = null;
    }
    return (through: last, newest: newest, mark: at?.microsecondsSinceEpoch);
  }

  void _queueReadPrefix(
    ConversationRecord conversation,
    Map<String, ChatMessage> newestBySender,
    ChatMessage readThrough,
    DateTime now,
    bool Function() current,
  ) {
    void queue({
      required ContactRecord contact,
      required String conversationId,
      required String acknowledgedMessageId,
    }) {
      if (!current()) return;
      if (acknowledgedMessageId.isEmpty) {
        return;
      }
      final me = _requireIdentity();
      // A debug-only switch (Settings shows it only there): a vault that has
      // it on must not go quiet on other builds.
      if (me.suppressReadReceipts && kDebugMode) {
        return;
      }
      readReceiptsSent++;
      // Queued first, then sent off this path: the queue is saved with the
      // caller's snapshot save, and the retry loop has whatever fails.
      _enqueuePendingAckDelivery(
        PendingAckDelivery(
          targetDeviceId: contact.deviceId,
          acknowledgedMessageId: acknowledgedMessageId,
          conversationId: conversationId,
          kind: PendingAckKind.read,
          lastAttemptedAt: now,
          attempts: 1,
        ),
      );
      _scheduleReceiptSend(contact.deviceId, conversationId);
    }

    if (conversation.kind == ConversationKind.group) {
      final group = _groupById(conversation.id);
      // A device that only shows the group (through another of this
      // account's devices) does not write to its members itself.
      if (group == null || !group.hasActiveMember(identity!.deviceId)) return;
      for (final MapEntry(key: senderId, value: message)
          in newestBySender.entries) {
        final member = _groupMemberContact(group, senderId);
        if (member == null) continue;
        queue(
          contact: member,
          conversationId: conversation.id,
          acknowledgedMessageId: message.id,
        );
      }
      return;
    }
    if (conversation.kind != ConversationKind.direct) return;
    // Saved messages are all this user's own: nothing to read.
    if (conversation.peerDeviceId != identity?.deviceId) {
      _syncToOwnDevices({
        'type': 'read',
        'chat': conversation.peerDeviceId,
        'at': readThrough.createdAt.toUtc().toIso8601String(),
        // Times differ between devices (each corrects clocks on its own):
        // the message itself is what both hold.
        'id': readThrough.id,
      });
    }
    if (!current()) return;
    final contact = _contactByDeviceId(conversation.peerDeviceId);
    if (contact == null) {
      return;
    }
    // Each of the contact's devices with messages just read gets a read
    // receipt for its newest one.
    for (final MapEntry(key: senderId, value: message)
        in newestBySender.entries) {
      if (senderId == contact.deviceId) continue;
      final sender = _contactByDeviceId(senderId);
      if (sender == null || sender.accountAnchorDeviceId != contact.deviceId) {
        continue;
      }
      queue(
        contact: sender,
        conversationId: message.conversationId,
        acknowledgedMessageId: message.id,
      );
    }
    final fromMain = newestBySender[contact.deviceId];
    if (fromMain == null) return;
    queue(
      contact: contact,
      conversationId: conversation.id,
      acknowledgedMessageId: fromMain.id,
    );
  }
}
