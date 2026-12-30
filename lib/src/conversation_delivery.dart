part of 'messenger_controller.dart';

ReceiptState _receiptState(DeliveryState state) => switch (state) {
  DeliveryState.pending => ReceiptState.pending,
  DeliveryState.local => ReceiptState.local,
  DeliveryState.relayed => ReceiptState.relayed,
  DeliveryState.delivered => ReceiptState.delivered,
  DeliveryState.read => ReceiptState.read,
  DeliveryState.canceled => ReceiptState.canceled,
  DeliveryState.failed => ReceiptState.failed,
};

DeliveryState _deliveryState(ReceiptState state) => switch (state) {
  ReceiptState.pending => DeliveryState.pending,
  ReceiptState.local => DeliveryState.local,
  ReceiptState.relayed => DeliveryState.relayed,
  ReceiptState.delivered => DeliveryState.delivered,
  ReceiptState.read => DeliveryState.read,
  ReceiptState.canceled => DeliveryState.canceled,
  ReceiptState.failed => DeliveryState.failed,
};

int _chatDeliveryFacts(ChatMessage row) =>
    _receiptState(row.state).index |
    (row.outbound ? 8 : 0) |
    (row.route == MessageRoute.plainMatrix ? 16 : 0);

typedef _ReceiptTrace = ({ChatMessage original, ChatMessage updated});

extension _ConversationDelivery on MessengerController {
  /// Publish the new list once. A duplicate receipt need not clone an
  /// immutable history and a single replacement need not rescan for totals.
  void _applyReceiptRows(
    int index,
    String id,
    ChatMessage Function(ChatMessage) apply, {
    bool inferredRead = false,
  }) {
    final current = _snapshot.conversations[index];
    final before = current.messages;
    final immutable = _hasImmutableHistory(current);
    final scope = receiptScope(
      before.length,
      immutable: immutable,
      through: inferredRead,
      targetOnly: inferredRead,
    );
    final ordinal = scope == ReceiptScope.indexed
        ? _historyIds.uniqueOrdinal(before, id, immutable: immutable)
        : null;
    List<ChatMessage>? changed;
    var replaced = -1;
    if (ordinal != null) {
      if (ordinal >= 0) {
        final original = before[ordinal];
        final row = apply(original);
        if (!identical(original, row)) {
          final base = before is _OwnedChatHistory ? before._rows : before;
          changed = HistoryChange.replaceOrdinal(base, ordinal, row);
          replaced = ordinal;
        }
      }
    } else {
      for (var i = 0; i < before.length; i++) {
        final original = before[i];
        final next = apply(original);
        if (identical(original, next)) continue;
        replaced = changed == null ? i : -1;
        (changed ??= List<ChatMessage>.of(before))[i] = next;
      }
    }
    if (changed != null || !immutable) {
      _publishReceiptRows(
        index,
        current,
        changed ?? List<ChatMessage>.of(before),
        immutable: immutable,
        replaced: replaced,
      );
    }
    _markConversationMutationForBatch();
  }

  void _publishReceiptRows(
    int index,
    ConversationRecord current,
    List<ChatMessage> changed, {
    required bool immutable,
    int replaced = -1,
    Map<int, ChatMessage>? batch,
  }) {
    final before = current.messages;
    final next = _OwnedChatHistory(changed);
    if (batch != null) {
      _deliveryCounts.replacedMany(before, next, batch);
      if (replaced < 0) {
        // Only a patch to the displayed last row can change the preview.
        final last = _chatPreviews[current]?.last;
        replaced = batch.keys.firstWhere(
          (i) => identical(before[i], last),
          orElse: () => batch.keys.first,
        );
      }
    } else if (immutable && replaced >= 0) {
      _deliveryCounts.replaced(before, next, replaced);
    }
    final conversations = List<ConversationRecord>.of(_snapshot.conversations);
    conversations[index] = current.copyWith(messages: next);
    if (immutable) {
      _historyIds.receipted(before, next);
      _historyTimes.receipted(before, next);
      _noticeTails[_directInboxOwner]?.receipted(before, next);
      _chatPreviews.receipted(current, conversations[index], replaced);
    }
    _snapshot = _snapshot.copyWith(conversations: conversations);
  }

  void _updateMessageState(
    String peerDeviceId,
    String messageId,
    DeliveryState state, {
    _DeliveryRoute? route,
  }) {
    if (messageId.isEmpty) return;
    final index = _snapshot.conversations.indexWhere(
      (chat) =>
          chat.kind == ConversationKind.direct &&
          chat.peerDeviceId == peerDeviceId,
    );
    if (index < 0) return;
    final requested = _receiptState(state);
    _applyReceiptRows(index, messageId, (message) {
      if (message.id != messageId) return message;
      final next = conversationTransition(
        _receiptState(message.state),
        requested,
      );
      if (next == null) return message;
      final updated = message.copyWith(
        state: _deliveryState(next),
        transportKind: route?.transportKind,
        transportPath: route?.path,
        transportDetail: route?.label,
        // Plain Matrix keeps its explicit user-selected mark.
        route: message.route == MessageRoute.plainMatrix
            ? null
            : route?.messageRoute,
      );
      _carrySendingTextRow(message, updated);
      return updated;
    });
    if (!state.awaitsRecipientAck) {
      _clearOutboundAttempt(peerDeviceId, messageId);
    }
  }

  void _updateGroupRecipientState(
    String groupId,
    String messageId,
    String recipientDeviceId,
    DeliveryState state, {
    DateTime? receiptAt,
    _ReceiptTrace? readTrace,
  }) {
    if (messageId.isEmpty || recipientDeviceId.isEmpty) return;
    final index = _snapshot.conversations.indexWhere(
      (chat) => chat.kind == ConversationKind.group && chat.id == groupId,
    );
    if (index < 0) return;
    if (state == DeliveryState.read) {
      final chat = _snapshot.conversations[index];
      final rows = chat.messages;
      var target = _historyIds.indexOf(
        rows,
        messageId,
        immutable: _hasImmutableHistory(chat),
      );
      if (target >= 0 && !rows[target].outbound) {
        // A legacy duplicate may have an inbound copy before the first
        // outbound one. The outbound row sets the group read boundary.
        target = rows.indexWhere((m) => m.id == messageId && m.outbound);
      }
      if (target < 0) return;
      if (receiptAt != null) {
        _readThrough.note(
          groupId,
          recipientDeviceId,
          rows[target].createdAt,
          receiptAt,
          group: true,
        );
      }
      _applyReadRows(
        index,
        target,
        recipientDeviceId,
        groupId: groupId,
        trace: readTrace,
      );
      return;
    }
    final requested = _receiptState(state);
    final changed = <String>[];
    final group = _groupById(groupId);
    _applyReceiptRows(index, messageId, (message) {
      if (!message.outbound || message.id != messageId) return message;
      final current = message.recipientStates[recipientDeviceId];
      if (current == null) return message;
      final next = conversationTransition(
        _receiptState(current),
        requested,
        group: true,
        file: message.groupFile != null,
        covered:
            state == DeliveryState.delivered &&
            receiptAt != null &&
            _readThrough.covers(
              groupId,
              recipientDeviceId,
              message.createdAt,
              receiptAt,
              group: true,
            ),
      );
      if (next == null) return message;
      final updatedState = _deliveryState(next);
      final states = Map<String, DeliveryState>.of(message.recipientStates)
        ..[recipientDeviceId] = updatedState;
      if (!updatedState.awaitsRecipientAck) {
        _clearOutboundAttempt(recipientDeviceId, message.id);
      }
      final aggregate = _aggregateGroupDeliveryState(states, group: group);
      final updated = message.copyWith(
        state: aggregate,
        recipientStates: states,
      );
      if (message.state != updated.state) changed.add(message.id);
      _carrySendingTextRow(message, updated);
      return updated;
    });
    for (final id in changed) {
      _syncGroupMessageToMirrors(groupId, id);
    }
  }

  DeliveryState _aggregateGroupDeliveryState(
    Map<String, DeliveryState> given, {
    GroupRecord? group,
  }) {
    final accounts = foldAccountDeliveryStates(group, given);
    return _deliveryState(
      aggregateConversation(accounts.values.map(_receiptState)),
    );
  }

  void _markMessagesReadThroughMessage(
    String peerDeviceId,
    String messageId, {
    String? reader,
    DateTime? signed,
    bool targetOnly = false,
    _ReceiptTrace? readTrace,
  }) {
    if (messageId.isEmpty) return;
    final index = _snapshot.conversations.indexWhere(
      (chat) =>
          chat.kind == ConversationKind.direct &&
          chat.peerDeviceId == peerDeviceId,
    );
    if (index < 0) return;
    final chat = _snapshot.conversations[index];
    final found = _historyIds.indexOf(
      chat.messages,
      messageId,
      immutable: _hasImmutableHistory(chat),
    );
    if (found < 0) return;
    final cutoff = chat.messages[found].createdAt;
    // A linked local copy or an inferred read carries no new evidence
    // about when the remote device read the message.
    if (reader != null && signed != null) {
      _readThrough.note(peerDeviceId, reader, cutoff, signed);
    }
    if (!targetOnly) {
      _applyReadRows(index, found, peerDeviceId, trace: readTrace);
      return;
    }
    // An overtaken delivery confirms this message alone.
    _applyReceiptRows(index, messageId, (message) {
      if (!message.outbound ||
          message.id != messageId ||
          message.createdAt.isAfter(cutoff)) {
        return message;
      }
      final next = conversationTransition(
        _receiptState(message.state),
        ReceiptState.read,
        through: true,
        file: message.attachment != null,
      );
      if (next == null) return message;
      _clearOutboundAttempt(peerDeviceId, message.id);
      return message.copyWith(state: _deliveryState(next));
    }, inferredRead: true);
  }

  // Keep the observed route and read time on the target only. The other
  // rows receive a state change only when their own delivery is proven.
  void _applyReadRows(
    int index,
    int target,
    String device, {
    String? groupId,
    _ReceiptTrace? trace,
  }) {
    final owner = _directInboxOwner;
    final source = _snapshot;
    final chat = source.conversations[index];
    final rows = chat.messages;
    final boundary = rows[target];
    final immutable = _hasImmutableHistory(chat);
    final group = groupId == null ? null : _groupById(groupId);
    final slots = selectReceiptReads(
      rows,
      group: groupId != null,
      facts: (row) {
        if (!row.outbound) return null;
        final state = groupId == null ? row.state : row.recipientStates[device];
        if (state == null) return null;
        return (
          state: _receiptState(state),
          target: row.id == boundary.id,
          later: row.createdAt.isAfter(boundary.createdAt),
          file: groupId == null
              ? row.attachment != null
              : row.groupFile != null,
        );
      },
    );
    bool current() =>
        !_historyInactive &&
        identical(owner, _directInboxOwner) &&
        identical(source, _snapshot);
    if (!current()) return;
    final observed = trace != null && identical(trace.original, boundary);
    final traceOnly = observed && !slots.contains(target);
    if (traceOnly) slots.add(target);
    final mirrors = <String>[];
    if (slots.isNotEmpty || !immutable) {
      final last = _chatPreviews[chat]?.last;
      var replaced = slots.firstOrNull ?? -1;
      final counts = <int, ChatMessage>{};
      ChatMessage update(int slot) {
        final original = rows[slot];
        if (identical(last, original)) replaced = slot;
        final row = slot == target && observed ? trace.updated : original;
        if (slot == target && traceOnly) return row;
        final ChatMessage updated;
        if (groupId == null) {
          updated = row.copyWith(state: DeliveryState.read);
        } else {
          final states = {...row.recipientStates, device: DeliveryState.read};
          final aggregate = _aggregateGroupDeliveryState(states, group: group);
          updated = row.copyWith(state: aggregate, recipientStates: states);
          if (aggregate != original.state) mirrors.add(row.id);
        }
        // Confirmed -> read has zero effect on either total. Keep only
        // changes that can cross a pending or awaiting-ack boundary.
        if (original.state != updated.state &&
            (original.state.awaitsRecipientAck ||
                updated.state.awaitsRecipientAck)) {
          counts[slot] = updated;
        }
        return updated;
      }

      final List<ChatMessage> next;
      if (immutable) {
        final base = rows is _OwnedChatHistory ? rows._rows : rows;
        next = HistoryChange.replaceSlots(base, slots, update);
      } else {
        // A caller-owned list must never become the shared prefix.
        next = List<ChatMessage>.of(rows);
        for (final slot in slots) {
          next[slot] = update(slot);
        }
      }
      if (!current()) return;
      for (final slot in slots) {
        final prior = rows[slot];
        if (slot != target || !traceOnly) {
          _clearOutboundAttempt(device, prior.id);
        }
        _carrySendingTextRow(prior, next[slot]);
      }
      _publishReceiptRows(
        index,
        chat,
        next,
        immutable: immutable,
        replaced: replaced,
        batch: immutable ? counts : null,
      );
      ActivityCounters.instance.noteRebuild('readReceiptRows');
    }
    _markConversationMutationForBatch();
    if (groupId == null) return;
    for (final id in mirrors) {
      if (_historyInactive || !identical(owner, _directInboxOwner)) return;
      _syncGroupMessageToMirrors(groupId, id);
    }
  }
}
