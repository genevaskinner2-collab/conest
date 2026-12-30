part of 'messenger_controller.dart';

// One ordinal, bound to the exact immutable history. Repeated copies of
// an old message need no second suffix scan. The first row is checked on
// every replay, including its sender, before consulting this ordinal.
final _checkedDirectCopy = Expando<int>();

extension _ConversationDirectIncoming on MessengerController {
  (ChatMessage?, bool) _directCopyRow(String chatId, RelayEnvelope envelope) {
    final id = envelope.messageId;
    bool conflicts(ChatMessage row) =>
        row.outbound ||
        row.senderDeviceId != envelope.senderDeviceId ||
        row.deleted ||
        row.attachment != null;

    // An absent chat must not construct a temporary conversation or call
    // the injectable clock after the owner check.
    for (final chat in _snapshot.conversations) {
      if (chat.kind != ConversationKind.direct || chat.peerDeviceId != chatId) {
        continue;
      }
      final rows = chat.messages;
      final immutable = _hasImmutableHistory(chat);
      final first = _historyIds.indexOf(rows, id, immutable: immutable);
      if (first < 0) break;
      final held = rows[first];
      if (conflicts(held)) return (held, true);
      if (first == rows.length - 1 ||
          immutable &&
              (_checkedDirectCopy[rows] == first ||
                  _historyIds.hasCompleteOrdinals(rows) &&
                      _historyIds.uniqueOrdinal(rows, id, immutable: true) ==
                          first)) {
        return (held, false);
      }
      // A legacy list may hold a later copy from another author.
      // Never acknowledge that row or collapse it into the first.
      for (var i = first + 1; i < rows.length; i++) {
        final row = rows[i];
        if (row.id == id && conflicts(row)) return (held, true);
      }
      if (immutable) _checkedDirectCopy[rows] = first;
      return (held, false);
    }
    return (null, false);
  }

  /// False keeps the relay lease available to the original inbox.
  Future<bool> _receiveDirectCopy(
    RelayEnvelope envelope,
    ContactRecord contact,
    PeerRouteKind ingress,
    void Function(String) markSeen,
  ) async {
    final owner = _directInboxOwner;
    if (!_directInboxCurrent(owner, envelope)) return false;
    final decoded = await _crypto.decryptDirectMessage(
      contact: contact,
      envelope: envelope,
    );
    final chatId = _chatIdFor(contact);
    final id = envelope.messageId;
    final device = envelope.senderDeviceId;
    final publication = beforeDirectPublicationForTesting;
    (DirectAction, ChatMessage?) project(DirectStage stage) {
      final current = _directInboxCurrent(owner, envelope);
      final sender = current && _directSenderCurrent(contact, ingress);
      final deleted =
          current &&
          (_locallyDeletedMessageIds.contains(id) ||
              _directDeleted(chatId, device, id));
      final (held, conflict) = sender && !deleted
          ? _directCopyRow(chatId, envelope)
          : (null, false);
      return (
        planDirectCopy(
          stage,
          current: current,
          sender: sender,
          deleted: deleted,
          known: held != null,
          conflict: conflict,
          preview: decoded.linkPreview != null || publication != null,
        ),
        held,
      );
    }

    var (action, _) = project(DirectStage.decoded);
    if (contact.pairingState != ContactPairingState.accepted &&
        action != DirectAction.discard &&
        action != DirectAction.retry) {
      _acceptedByTraffic(contact, sentAt: envelope.createdAt);
      action = project(DirectStage.decoded).$1;
    }
    if (action == DirectAction.preview || action == DirectAction.append) {
      // The clock is injectable. Read it before the final live check, as
      // it can also retire the owner or replace the conversation.
      final createdAt = _localTimeOf(device, envelope.createdAt);
      LinkPreview? preview;
      if (action == DirectAction.preview) {
        preview = await _receivedPreview(decoded.linkPreview, decoded.body);
        if (publication != null) await publication();
      }
      action = project(DirectStage.previewed).$1;
      if (action == DirectAction.append) {
        final inbound = ChatMessage(
          id: id,
          conversationId: envelope.conversationId,
          senderDeviceId: device,
          recipientDeviceId: envelope.recipientDeviceId,
          body: decoded.body,
          outbound: false,
          state: DeliveryState.delivered,
          createdAt: createdAt,
          replyToMessageId: decoded.replyToMessageId,
          replySnippet: decoded.replySnippet,
          replySenderDeviceId: decoded.replySenderDeviceId,
          replySenderDisplayName: decoded.replySenderDisplayName,
          route: _ingressRoute,
          linkPreview: preview,
        );
        if (!_upsertMessage(chatId, inbound, inboxOwner: owner)) return false;
        _noteSeenForOwnDevices(chatId, id);
        _syncReceivedMessage(chatId, _applyEarlyMessageEdit(chatId, inbound));
        _flushContactSoon(device);
        await _applyDeferredDirectReactions(chatId, id);
        final (next, held) = project(DirectStage.published);
        if (next != DirectAction.notify) return next != DirectAction.retry;
        _showInboundMessageNotification(
          contact: _contactByDeviceId(chatId) ?? contact,
          body: held!.body,
        );
        if (!_directInboxCurrent(owner, envelope)) return false;
        if (!_directSenderCurrent(contact, ingress)) return true;
        action = DirectAction.acknowledge;
      }
    }
    if (action != DirectAction.acknowledge) {
      return action != DirectAction.retry;
    }
    _reachability.noteAnySignal(device, at: envelope.createdAt);
    await _sendAck(contact: contact, envelope: envelope);
    final (completion, _) = project(DirectStage.acknowledged);
    if (completion == DirectAction.record) {
      _rememberMessageDigest(envelope);
      markSeen(id);
    }
    return completion != DirectAction.retry;
  }
}
