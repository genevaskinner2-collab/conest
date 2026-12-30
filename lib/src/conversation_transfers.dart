part of 'messenger_controller.dart';

final _transferBadges = Expando<TransferBadgeIndex>();

extension _ConversationTransfers on MessengerController {
  TransferProjection _transferProjection(
    ChatMessage message,
    TransferSession? session,
    _OutboundAttachmentState? outbound,
    _InboundAttachmentState? inbound, {
    int? preparing,
  }) {
    final id = message.attachment!.id;
    return projectTransfer(
      session: session?.state.index,
      delivery: _receiptState(message.state),
      recovering: _recoveringRelaySpools.containsKey(id),
      live: outbound != null || inbound != null,
      paused: outbound?.paused ?? inbound?.paused ?? false,
      finalizing: inbound?.finalizing ?? false,
      verifying: outbound?.peerVerifying ?? false,
      awaiting: inbound?.awaitingAcceptance ?? false,
      available: session == null && attachmentAvailableLocally(id),
      preparingBytes: preparing != null,
      peerBytes: outbound?.peerReceivedBytes != null,
      receivedBytes: inbound != null,
    );
  }

  TransferSelection<ChatMessage, TransferSession> _transferSelection(
    VaultSnapshot snapshot, {
    required bool badge,
  }) => TransferSelection<ChatMessage, TransferSession>(
    badge: badge,
    sessions: snapshot.transferSessions,
    id: (session) => session.id,
    state: (session) => session.state.index,
    inbound: _inboundAttachments,
    outbound: _outboundAttachments,
    dismissed: _dismissedTransferIds,
  );

  int _countTransferBadge() {
    final snapshot = _snapshot;
    if (_outboundAttachments.isEmpty &&
        _inboundAttachments.isEmpty &&
        snapshot.transferSessions.isEmpty) {
      return 0;
    }
    final selection = _transferSelection(snapshot, badge: true);
    if (selection.complete) return 0;
    var count = 0;
    void include(ChatMessage row, TransferSession? session) {
      final id = row.attachment!.id;
      final plan = _transferProjection(
        row,
        session,
        _outboundAttachments[id],
        _inboundAttachments[id],
      );
      if (plan.counted) count++;
    }

    for (final chat in snapshot.conversations) {
      final saved = isSavedMessages(chat.peerDeviceId);
      final rows = chat.messages;
      final immutable = _hasImmutableHistory(chat);
      final ready = immutable ? _attachmentRows[rows] : null;
      final files = immutable && ready == null
          ? _startupAttachmentRows[rows]
          : null;
      if (ready != null) {
        selection.indexed(ready, saved, include);
      } else if (immutable && (files == null || files.length < 512)) {
        selection.indexed(_attachmentsIn(chat), saved, include);
      } else if (files == null ||
          !selection.startup(
            _transferBadges[_directInboxOwner] ??= TransferBadgeIndex(),
            files,
            saved,
            (row) => row.attachment!.id,
            include,
          )) {
        for (final row in files ?? rows) {
          final id = row.attachment?.id;
          if (id == null) continue;
          selection.offerBadge(id, row, saved, include);
          if (selection.complete) return count;
        }
      }
      if (selection.complete) break;
    }
    return count;
  }

  List<TransferSnapshot> _visibleTransferSnapshots() {
    final snapshot = _snapshot;
    final selection = _transferSelection(snapshot, badge: false);
    final positions = <String, int>{};
    for (final queue in _outboundQueueByContact.values) {
      for (final (index, id) in queue.indexed) {
        positions[id] ??= index + 1;
      }
    }
    final result = <TransferSnapshot>[];
    void include(ChatMessage row, TransferSession? session) {
      final priority = positions[row.attachment!.id] ?? 0;
      result.add(_transferSnapshot(row, session, priority));
    }

    final chats = snapshot.conversations;
    for (var i = 0; i < chats.length; i++) {
      final chat = chats[i];
      selection.indexed(
        _attachmentsIn(chat),
        isSavedMessages(chat.peerDeviceId),
        include,
        last: i == chats.length - 1,
      );
    }
    return List.unmodifiable(result);
  }
}
