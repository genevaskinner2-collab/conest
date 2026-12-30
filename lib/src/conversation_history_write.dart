part of 'messenger_controller.dart';

// These lists are freshly created by the controller. An arbitrary view
// supplied by a caller may still have a mutable backing list.
final class _OwnedChatHistory extends UnmodifiableListView<ChatMessage> {
  _OwnedChatHistory(this._rows) : super(_rows);

  final List<ChatMessage> _rows;
}

extension _ConversationHistoryWrite on MessengerController {
  bool _upsertMessage(
    String peerDeviceId,
    ChatMessage message, {
    Object? inboxOwner,
  }) => _writeChatRow(
    ConversationKind.direct,
    peerDeviceId,
    message,
    inboxOwner: inboxOwner,
  );

  void _upsertGroupMessage(String groupId, ChatMessage message) {
    _writeChatRow(ConversationKind.group, groupId, message);
  }

  bool _upsertLanLobbyMessage(ChatMessage message) => _writeChatRow(
    ConversationKind.lanLobby,
    _lanLobbyMailboxId,
    message,
    inboxOwner: _directInboxOwner,
  );

  bool _writeChatRow(
    ConversationKind kind,
    String peer,
    ChatMessage message, {
    Object? inboxOwner,
  }) {
    final owner = _directInboxOwner;
    final contacts = _snapshot.contacts;
    final groups = _snapshot.groups;
    final source = _snapshot.conversations;
    final group = kind == ConversationKind.group;
    if (group && _groupChatHidden(peer)) return false;
    if (kind == ConversationKind.direct &&
        !message.outbound &&
        _directDeleted(peer, message.senderDeviceId, message.id)) {
      return false;
    }
    final index = source.indexWhere(
      (chat) =>
          chat.kind == kind &&
          switch (kind) {
            ConversationKind.direct => chat.peerDeviceId == peer,
            ConversationKind.group => chat.id == peer,
            ConversationKind.lanLobby => true,
          },
    );
    final chat = index < 0 ? null : source[index];
    final previous = chat?.messages ?? const <ChatMessage>[];
    final immutable = chat != null && _hasImmutableHistory(chat);
    final found = _historyIds.indexOf(
      previous,
      message.id,
      immutable: immutable,
    );
    if (kind == ConversationKind.lanLobby && found >= 0) return false;
    final before = found < 0 ? null : previous[found];
    final length = previous.length;
    final change = HistoryChange.plan(
      length,
      found,
      group: group,
      immutable: immutable,
      outbound: message.outbound,
      suppliedArrival: message.receivedAt != null,
      previousArrival: before?.receivedAt != null,
      bodyChanged: before?.body != message.body,
      deletionChanged: before?.deleted != message.deleted,
      editChanged: before?.editedAt != message.editedAt,
      reactionsChanged:
          group &&
          before != null &&
          !MessengerController._sameReactions(
            before.reactions,
            message.reactions,
          ),
    );
    final row = switch (change.arrival) {
      HistoryArrival.supplied => message,
      HistoryArrival.existing => message.copyWith(
        receivedAt: before!.receivedAt,
      ),
      HistoryArrival.local => message.copyWith(receivedAt: _now()),
    };
    // A caller-supplied clock may have retired a profile, removed a peer
    // or replaced an entire history while deciding the arrival time.
    if (_disposed ||
        !identical(owner, _directInboxOwner) ||
        !identical(source, _snapshot.conversations) ||
        (group && !identical(groups, _snapshot.groups)) ||
        previous.length != length ||
        (inboxOwner != null &&
            (_historyInactive ||
                !identical(inboxOwner, owner) ||
                !identical(contacts, _snapshot.contacts)))) {
      return false;
    }
    if (!immutable &&
        change.arrival == HistoryArrival.local &&
        previous.any((candidate) => candidate.id == row.id)) {
      return false;
    }
    final base = previous is _OwnedChatHistory ? previous._rows : previous;
    final next = _OwnedChatHistory(
      change.apply(
        base,
        (candidate) => candidate.id == row.id,
        insert: row,
        indexedFirst: immutable && found >= 0 ? found : null,
        unique:
            immutable &&
            found >= 0 &&
            _historyIds.hasCompleteOrdinals(previous) &&
            _historyIds.uniqueOrdinal(previous, row.id, immutable: true) ==
                found,
      ),
    );
    final conversations = List<ConversationRecord>.of(source);
    if (chat == null) {
      final id = switch (kind) {
        ConversationKind.direct => _crypto.conversationIdFor(peer),
        ConversationKind.group => peer,
        ConversationKind.lanLobby => _lanLobbyConversationId,
      };
      conversations.add(
        ConversationRecord(
          id: id,
          kind: kind,
          peerDeviceId: peer,
          messages: next,
          lastReadAt: row.outbound ? row.createdAt : null,
        ),
      );
    } else {
      conversations[index] = chat.copyWith(messages: next);
      if (immutable) {
        _deliveryCounts.upserted(previous, next, found);
        if (group) _verifiedGroupOrders.upserted(previous, next, found);
        if (found == length - 1 && found >= 0 && next.length == length) {
          // Replacing the last occurrence in place preserves every ID.
          // Its content, attachment and timeline indexes still invalidate.
          _historyIds.receipted(previous, next);
        }
        if (change.appends) {
          _chatPreviews.appended(this, chat, conversations[index], row);
          _noticeTails[owner]?.appended(previous, next);
          _historyIds.appended(previous, next);
          if (kind == ConversationKind.direct) {
            _historyTimes.appended(previous, next);
          }
          final rows = _attachmentRows[previous];
          if (rows != null) {
            _attachmentRows[previous] = null;
            MessengerController._indexAttachment(rows, row);
            _attachmentRows[next] = rows;
          }
        }
      }
    }
    _digestCache = null;
    _snapshot = _snapshot.copyWith(conversations: conversations);
    if (change.mirror) {
      scheduleMicrotask(() {
        if (!_disposed && identical(owner, _directInboxOwner)) {
          _syncGroupMessageToMirrors(peer, row.id);
        }
      });
    }
    _markConversationMutationForBatch();
    return true;
  }

  void _deleteMessage(
    String peerDeviceId,
    String messageId, {
    ConversationKind kind = ConversationKind.direct,
    bool scoped = false,
    List<Future<void>>? retiring,
  }) {
    if (_disposed || messageId.isEmpty) return;
    final owner = _directInboxOwner;
    _digestCache = null;
    _clearOutboundAttempt(peerDeviceId, messageId);
    if (!scoped) {
      _locallyDeletedMessageIds.add(messageId);
      _markSeen(messageId);
    }
    _excludePendingHistory(peerDeviceId, messageId);
    final source = _snapshot.conversations;
    final index = source.indexWhere(
      (chat) => chat.kind == kind && chat.peerDeviceId == peerDeviceId,
    );
    if (index < 0) return;
    final chat = source[index];
    final previous = chat.messages;
    final immutable = _hasImmutableHistory(chat);
    final found = _historyIds.indexOf(
      previous,
      messageId,
      immutable: immutable,
    );
    final change = HistoryChange.plan(previous.length, found, remove: true);
    if (change.action == HistoryMutation.idle) return;
    final attachmentId = previous[found].attachment?.id;
    final base = previous is _OwnedChatHistory ? previous._rows : previous;
    final rows = change.apply(
      base,
      (message) => message.id == messageId,
      indexedFirst: immutable ? found : null,
      unique:
          immutable &&
          _historyIds.hasCompleteOrdinals(previous) &&
          _historyIds.uniqueOrdinal(previous, messageId, immutable: true) ==
              found,
    );
    final conversations = List<ConversationRecord>.of(source)
      ..[index] = chat.copyWith(messages: _OwnedChatHistory(rows));
    _snapshot = _snapshot.copyWith(conversations: conversations);
    _markConversationMutationForBatch();
    if (_disposed || !identical(owner, _directInboxOwner)) return;
    if (attachmentId != null) {
      _dropLeftBlobs(attachmentId);
      _outboundRetryTimers.remove(attachmentId)?.cancel();
      final outbound = _outboundAttachments.remove(attachmentId);
      final inbound = _inboundAttachments.remove(attachmentId);
      inbound?.retryTimer?.cancel();
      _assembledAttachments.remove(attachmentId);
      _removeTransferSession(attachmentId);
      final cleanup = _deleteAttachmentArtifacts(
        attachmentId,
        inbound: inbound,
        outbound: outbound,
        removed: previous[found].attachment,
      );
      if (retiring == null) {
        unawaited(cleanup);
      } else {
        retiring.add(cleanup);
      }
      // If this was the active outbound for the peer, free the slot and
      // pump the queue so the next pending attachment can dispatch. The
      // helper also drops poll cadence back to idle when the last
      // transfer ends; cover the inbound-removed case here too.
      _clearActiveOutbound(peerDeviceId, attachmentId);
      if (inbound != null && !hasActiveTransfer) _reschedulePolling();
      // Drop the id from any queue snapshots as well.
      _outboundQueueByContact[peerDeviceId]?.remove(attachmentId);
      final peerContact = _contactByDeviceId(peerDeviceId);
      if (peerContact != null) _pumpOutboundQueue(peerContact);
    }
  }
}
