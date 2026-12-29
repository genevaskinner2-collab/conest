part of 'messenger_controller.dart';

// These weakly held maxima are tied to the exact immutable rows. Replacing
// the vault, rolling back a snapshot or editing a mutable list cannot carry
// a verified bound into a different history.
final _verifiedGroupOrders = VerifiedGroupOrder<ChatMessage>(
  (row) => row.groupHistoryClaimed ? 0 : row.groupHistoryLamport ?? 0,
);

enum _GroupPublication { discard, retry, accepted }

extension _ConversationGroupIncoming on MessengerController {
  /// Only a published copy may supply the digest for future receipt replays.
  Future<_GroupPublication> _handleGroupMessage(
    RelayEnvelope envelope,
    PeerRouteKind ingress,
  ) async {
    final owner = _directInboxOwner;
    final id = envelope.messageId;
    final chatId = envelope.conversationId;
    final device = envelope.senderDeviceId;

    (GroupRecord, ContactRecord)? authority() {
      if (!conestActive ||
          !_directInboxCurrent(owner, envelope) ||
          _locallyDeletedMessageIds.contains(id)) {
        return null;
      }
      final group = _groupById(chatId);
      if (group == null ||
          group.localRemovedAt != null ||
          !group.hasActiveMember(envelope.recipientDeviceId) ||
          !group.hasActiveMember(device) ||
          group.removedDeviceIds.contains(device)) {
        return null;
      }
      final sender = _groupMemberContact(group, device);
      if (sender == null ||
          sender.pendingVerification ||
          sender.replacedByDeviceId != null ||
          sender.accountId != envelope.senderAccountId ||
          _droppedByIngressMode(sender, ingress)) {
        return null;
      }
      return (group, sender);
    }

    final initial = authority();
    if (initial == null) return _GroupPublication.discard;
    bool matches((GroupRecord, ContactRecord) current) =>
        current.$1.createdAt == initial.$1.createdAt &&
        initial.$2.sameRecipientAs(current.$2);
    final decoded = await _crypto.decryptMessage(
      contact: initial.$2,
      envelope: envelope,
    );
    var live = authority();
    if (live == null || !matches(live)) {
      return _GroupPublication.discard;
    }
    final payload = _crypto.decodeGroupMessagePayload(decoded);
    if (payload.groupId != chatId) return _GroupPublication.discard;
    final order = payload.historyOrder;

    (LiveGroupAction, ChatMessage?) project(GroupRecord group) {
      final chat = _groupConversation(chatId);
      final rows = chat.messages;
      final immutable = _hasImmutableHistory(chat);
      final found = _historyIds.indexOf(rows, id, immutable: immutable);
      final known = found < 0 ? null : rows[found];
      var conflict =
          known != null && (known.senderDeviceId != device || known.outbound);
      // A malformed legacy history may contain another author's duplicate
      // later in the list. Never remove that row while attaching an order.
      if (known != null && !conflict) {
        for (var i = found + 1; i < rows.length; i++) {
          final row = rows[i];
          if (row.id == id &&
              (row.senderDeviceId != device || row.outbound || row.deleted)) {
            conflict = true;
            break;
          }
        }
      }
      final action = planLiveGroupCopy(
        version: payload.membershipVersion,
        currentVersion: group.membershipVersion,
        verifiedLamport: order == null || known?.groupHistoryLamport != null
            ? 0
            : _verifiedGroupOrders.latest(rows, immutable: immutable),
        claim: order?.lamport,
        known: known != null,
        hasOrder: known?.groupHistoryLamport != null,
        conflict: conflict,
        deleted:
            known?.deleted == true || _locallyDeletedMessageIds.contains(id),
      );
      return (action, known);
    }

    var (action, known) = project(live.$1);
    LinkPreview? preview;
    final publication = beforeGroupPublicationForTesting;
    if ((action == LiveGroupAction.append ||
            action == LiveGroupAction.appendOrdered) &&
        (payload.linkPreview != null || publication != null)) {
      preview = await _receivedPreview(payload.linkPreview, payload.body);
      if (publication != null) await publication();
      // Signed history, deletion, a new owner or revocation may have won the
      // race while the optional image was being decoded.
      live = authority();
      if (live == null || !matches(live)) {
        return _GroupPublication.discard;
      }
      (action, known) = project(live.$1);
    }
    final (group, sender) = live;
    if (action == LiveGroupAction.reject) return _GroupPublication.discard;
    if (action != LiveGroupAction.acknowledge) {
      final ordered = action == LiveGroupAction.appendOrdered && order != null;
      final row = action == LiveGroupAction.attachOrder
          ? known!.copyWith(
              groupHistoryLamport: order!.lamport,
              groupHistoryAuthorDeviceId: device,
              groupHistorySequence: order.sequence,
              groupHistoryEventId: order.eventId,
              groupHistoryClaimed: true,
            )
          : ChatMessage(
              id: id,
              conversationId: chatId,
              senderDeviceId: device,
              recipientDeviceId: envelope.recipientDeviceId,
              body: payload.body,
              outbound: false,
              state: DeliveryState.delivered,
              createdAt: _localTimeOf(device, envelope.createdAt),
              groupHistoryLamport: ordered ? order.lamport : null,
              groupHistoryAuthorDeviceId: ordered ? device : null,
              groupHistorySequence: ordered ? order.sequence : null,
              groupHistoryEventId: ordered ? order.eventId : null,
              groupHistoryClaimed: ordered,
              senderDisplayName: payload.senderDisplayName ?? sender.alias,
              route: _ingressRoute,
              replyToMessageId: payload.replyToMessageId,
              replySnippet: payload.replySnippet,
              replySenderDeviceId: payload.replySenderDeviceId,
              replySenderDisplayName: payload.replySenderDisplayName,
              linkPreview: preview,
            );
      if (!_writeChatRow(
        ConversationKind.group,
        chatId,
        row,
        inboxOwner: owner,
      )) {
        return _GroupPublication.retry;
      }
      if (known == null) {
        _showInboundGroupNotification(
          group: group,
          sender: sender,
          body: payload.body,
          replyToDeviceId: payload.replySenderDeviceId,
        );
      }
    }
    _reachability.noteAnySignal(device, at: envelope.createdAt);
    await _sendAck(contact: sender, envelope: envelope);
    if (payload.historySupported) {
      final current = authority();
      if (current != null && matches(current)) {
        _scheduleGroupHistorySync(chatId, device, passOn: false);
      }
    }
    return _GroupPublication.accepted;
  }
}
