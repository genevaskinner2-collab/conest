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

extension _ConversationDelivery on MessengerController {
  /// Publish the new list once. A duplicate receipt need not clone an
  /// immutable history and a single replacement need not rescan for totals.
  void _applyReceiptRows(
    int index,
    String id,
    ChatMessage Function(ChatMessage, bool) apply, {
    bool through = false,
    bool targetOnly = false,
  }) {
    final current = _snapshot.conversations[index];
    final before = current.messages;
    final immutable = _hasImmutableHistory(current);
    final scope = receiptScope(
      before.length,
      immutable: immutable,
      through: through,
      targetOnly: targetOnly,
    );
    final ordinal = scope == ReceiptScope.indexed
        ? _historyIds.uniqueOrdinal(before, id, immutable: immutable)
        : null;
    List<ChatMessage>? changed;
    var replaced = -1;
    if (ordinal != null) {
      if (ordinal >= 0) {
        final original = before[ordinal];
        final row = apply(original, false);
        if (!identical(original, row)) {
          final base = before is _OwnedChatHistory ? before._rows : before;
          changed = HistoryChange.replaceOrdinal(base, ordinal, row);
          replaced = ordinal;
        }
      }
    } else {
      for (var i = 0; i < before.length; i++) {
        final original = before[i];
        final next = apply(original, scope == ReceiptScope.through);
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
      // Only a patch to the displayed last row can change the preview.
      final last = _chatPreviews[current]?.last;
      replaced = batch.keys.firstWhere(
        (i) => identical(before[i], last),
        orElse: () => batch.keys.first,
      );
    } else if (immutable && replaced >= 0) {
      _deliveryCounts.replaced(before, next, replaced);
    }
    final conversations = List<ConversationRecord>.of(_snapshot.conversations);
    conversations[index] = current.copyWith(messages: next);
    if (immutable) {
      _historyIds.receipted(before, next);
      _historyTimes.receipted(before, next);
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
    _applyReceiptRows(index, messageId, (message, _) {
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
  }) {
    if (messageId.isEmpty || recipientDeviceId.isEmpty) return;
    final index = _snapshot.conversations.indexWhere(
      (chat) => chat.kind == ConversationKind.group && chat.id == groupId,
    );
    if (index < 0) return;
    final through = state == DeliveryState.read
        ? _snapshot.conversations[index].messages
              .where((m) => m.id == messageId && m.outbound)
              .firstOrNull
        : null;
    if (through != null && receiptAt != null) {
      _readThrough.note(
        groupId,
        recipientDeviceId,
        through.createdAt,
        receiptAt,
        group: true,
      );
    }
    final requested = _receiptState(state);
    final changed = <String>[];
    final group = _groupById(groupId);
    _applyReceiptRows(index, messageId, (message, all) {
      if (!message.outbound) return message;
      final other = message.id != messageId;
      if (other &&
          (!all ||
              through == null ||
              message.createdAt.isAfter(through.createdAt))) {
        return message;
      }
      final current = message.recipientStates[recipientDeviceId];
      if (current == null) return message;
      final next = conversationTransition(
        _receiptState(current),
        requested,
        group: true,
        other: other,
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
    }, through: through != null);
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
    _applyReceiptRows(
      index,
      messageId,
      (message, all) {
        if (!message.outbound ||
            (!all && message.id != messageId) ||
            message.createdAt.isAfter(cutoff)) {
          return message;
        }
        final next = conversationTransition(
          _receiptState(message.state),
          ReceiptState.read,
          through: true,
          other: message.id != messageId,
          file: message.attachment != null,
        );
        if (next == null) return message;
        _clearOutboundAttempt(peerDeviceId, message.id);
        return message.copyWith(state: _deliveryState(next));
      },
      through: true,
      targetOnly: targetOnly,
    );
  }
}
