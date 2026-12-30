part of 'messenger_controller.dart';

BodyRevision _bodyRevision(
  ChatMessage? row,
  String body, {
  required bool bound,
  bool saved = false,
}) => BodyRevision(
  present: row != null,
  outbound: row?.outbound ?? false,
  deleted: row?.deleted ?? false,
  canceled: row?.state == DeliveryState.canceled,
  pending: row?.state == DeliveryState.pending,
  saved: saved,
  bound: bound,
  blank: body.trim().isEmpty,
  sameBody: row?.body == body,
  previous: row?.editedAt,
);

typedef _EarlyMessageEdit = ({
  String envelopeId,
  String conversation,
  ContactRecord sender,
  String recipient,
  PeerRouteKind ingress,
  String body,
  DateTime editedAt,
});

/// Only the newest authenticated revision for a missing original is useful.
/// Keep the plaintext bounded independently of the ordinary replay ledger.
class _EarlyMessageEdits {
  final _held = <(String, String), _EarlyMessageEdit>{};
  int _units = 0;
  static const _limit = 256 * 1024;

  void clear() {
    _held.clear();
    _units = 0;
  }

  _EarlyMessageEdit? remove(String sender, String target) {
    final row = _held.remove((sender, target));
    if (row != null) _units -= row.body.length;
    return row;
  }

  void remember(String target, _EarlyMessageEdit edit) {
    if (target.length > 160 || edit.body.length > _limit) return;
    final key = (edit.sender.deviceId, target);
    final old = _held[key];
    if (old != null && !edit.editedAt.isAfter(old.editedAt)) return;
    remove(key.$1, key.$2);
    while (_held.length >= 128 || _units + edit.body.length > _limit) {
      final first = _held.keys.first;
      remove(first.$1, first.$2);
    }
    _held[key] = edit;
    _units += edit.body.length;
  }
}

extension ConversationEdits on MessengerController {
  /// Only the exact body previewed in the picker can be forwarded.
  /// Route traces and delivery receipts do not invalidate a selection.
  bool forwardTextCurrent(ChatMessage selected) {
    if (_disposed || identity == null || selected.deleted) return false;
    final group = _groupById(selected.conversationId);
    final peer = selected.outbound
        ? selected.recipientDeviceId
        : selected.senderDeviceId;
    final contact = _contactByDeviceId(peer);
    final chat = group != null
        ? _groupConversation(group.groupId)
        : _conversationFor(contact == null ? peer : _chatIdFor(contact));
    final index = _historyIds.indexOf(
      chat.messages,
      selected.id,
      immutable: _hasImmutableHistory(chat),
    );
    final row = index < 0 ? null : chat.messages[index];
    return _bodyRevision(
      row,
      selected.body,
      bound:
          row != null &&
          row.attachment == null &&
          row.groupFile == null &&
          row.conversationId == selected.conversationId &&
          row.senderDeviceId == selected.senderDeviceId &&
          row.recipientDeviceId == selected.recipientDeviceId &&
          row.outbound == selected.outbound &&
          row.createdAt.isAtSameMomentAs(selected.createdAt),
    ).current(selected.editedAt, publish: false);
  }

  Future<void> _editMessage({
    required ContactRecord contact,
    required String messageId,
    required String body,
  }) async {
    final trimmed = body.trim();
    final owner = _contactApprovalGeneration;
    final now = _now();
    if (_disposed || !identical(owner, _contactApprovalGeneration)) return;
    final me = _requireIdentity();
    final peer = contact.deviceId;
    final message = _messageById(peer, messageId);
    final saved = isSavedMessages(peer);
    final plan = _bodyRevision(
      message,
      trimmed,
      bound: messageId.isNotEmpty,
      saved: saved,
    ).local(now: now, deviceId: me.deviceId, stored: message?.editClock);
    final editedAt = DateTime.fromMillisecondsSinceEpoch(
      plan.clock.milliseconds,
      isUtc: true,
    );
    final changed = _updateMessageBody(
      peer,
      message!,
      body: trimmed,
      editedAt: editedAt,
      editClock: plan.clock.encode(),
      saved: saved,
    );
    if (changed == null) return;
    await _persist('Message edited locally.');
    if (!plan.publish ||
        _disposed ||
        !identical(owner, _contactApprovalGeneration)) {
      return;
    }
    await _queueBodyRevision(contact, changed, owner);
  }

  Future<void> _queueBodyRevision(
    ContactRecord contact,
    ChatMessage changed,
    Object owner,
  ) async {
    final peer = contact.deviceId;
    final editedAt = changed.editedAt;
    if (editedAt == null || !identical(owner, appModeOwner)) return;
    final payload = QueuedEnvelopePayload(
      kind: 'message_edit',
      messageId: _randomId('edit'),
      conversationId: _crypto.conversationIdFor(peer),
      plaintext: jsonEncode({
        'targetMessageId': changed.id,
        'body': changed.body,
        'editedAt': editedAt.toIso8601String(),
      }),
      createdAt: _now().toUtc(),
    );
    final editCurrent = _outgoingEditCurrent(contact, payload);
    if (!identical(owner, _contactApprovalGeneration) || !editCurrent()) {
      return;
    }
    await _enqueueAndDeliverEnvelope(
      editCurrent: editCurrent,
      contact: contact,
      payload: payload,
      kind: PendingAckKind.messageEdit,
    );
    if (!_disposed && identical(owner, _contactApprovalGeneration)) {
      await _persist('Message edit queued to ${contact.alias}.');
    }
  }

  /// Parse once per attempt, even if a transport checks every fragment.
  bool Function() _outgoingEditCurrent(
    ContactRecord contact,
    QueuedEnvelopePayload payload,
  ) {
    final owner = _contactApprovalGeneration;
    final Object? decoded;
    try {
      decoded = jsonDecode(payload.plaintext);
    } on FormatException {
      return () => false;
    }
    if (decoded is! Map<String, dynamic>) return () => false;
    final target = decoded['targetMessageId'];
    final body = decoded['body'];
    final stamp = decoded['editedAt'];
    final edited = stamp is String ? DateTime.tryParse(stamp) : null;
    if (target is! String || body is! String || edited == null) {
      return () => false;
    }
    final peer = contact.deviceId;
    if (identity == null ||
        payload.kind != 'message_edit' ||
        payload.conversationId != _crypto.conversationIdFor(peer)) {
      return () => false;
    }
    ChatMessage? checked;
    return () {
      if (_disposed ||
          identity == null ||
          !identical(owner, _contactApprovalGeneration)) {
        return false;
      }
      final live = _contactByDeviceId(peer);
      if (live == null ||
          !live.canSendOutbound ||
          live.accountId != contact.accountId ||
          live.pairingRequestId != contact.pairingRequestId ||
          !MessengerController._sameKeys(live, contact)) {
        return false;
      }
      final row = _messageById(peer, target);
      if (row != null && identical(checked, row)) return true;
      final valid = _bodyRevision(
        row,
        body,
        saved: isSavedMessages(peer),
        bound: true,
      ).current(edited, publish: true);
      if (valid) checked = row;
      return valid;
    };
  }

  Future<bool> _handleMessageEdit(
    RelayEnvelope envelope,
    PeerRouteKind ingress,
  ) async {
    final owner = _directInboxOwner;
    final contact = _contactByDeviceId(envelope.senderDeviceId);
    if (contact == null || contact.accountId != envelope.senderAccountId) {
      return true;
    }
    final decoded = await _crypto.decryptMessage(
      contact: contact,
      envelope: envelope,
    );
    if (!_directInboxCurrent(owner, envelope) ||
        !_directSenderCurrent(contact, ingress)) {
      return false;
    }
    if (envelope.conversationId !=
        _crypto.conversationIdFor(contact.deviceId)) {
      return true;
    }
    final data = jsonDecode(decoded);
    if (data is! Map<String, dynamic>) return true;
    final target = data['targetMessageId'];
    final body = data['body'];
    if (target is! String ||
        target.isEmpty ||
        body is! String ||
        body.trim().isEmpty) {
      return true;
    }
    final stamp = data['editedAt'];
    final edited =
        (stamp is String ? DateTime.tryParse(stamp) : null) ??
        envelope.createdAt;
    final edit = (
      envelopeId: envelope.messageId,
      conversation: envelope.conversationId,
      sender: contact,
      recipient: envelope.recipientDeviceId,
      ingress: ingress,
      body: body,
      editedAt: edited,
    );
    final chat = _chatIdFor(contact);
    final row = _messageById(chat, target);
    if (row == null) {
      if (_directDeleted(chat, contact.deviceId, target)) return true;
      _earlyMessageEdits.remember(target, edit);
      return false;
    }
    if (_applyIncomingEdit(chat, row, edit) != null) {
      await _persist('Updated edited message from ${contact.alias}.');
    }
    return _directInboxCurrent(owner, envelope);
  }

  ChatMessage _applyEarlyMessageEdit(String chat, ChatMessage original) {
    final edit = _earlyMessageEdits.remove(
      original.senderDeviceId,
      original.id,
    );
    if (edit == null || !_directSenderCurrent(edit.sender, edit.ingress)) {
      return original;
    }
    final row = _messageById(chat, original.id);
    if (row == null) return original;
    final changed = _applyIncomingEdit(chat, row, edit);
    if (changed != null) _markSeen(edit.envelopeId);
    return changed ?? original;
  }

  ChatMessage? _applyIncomingEdit(
    String chat,
    ChatMessage row,
    _EarlyMessageEdit edit,
  ) {
    final revision = _bodyRevision(
      row,
      edit.body,
      bound:
          row.senderDeviceId == edit.sender.deviceId &&
          row.recipientDeviceId == edit.recipient &&
          row.conversationId == edit.conversation,
    );
    if (!revision.incoming(edit.editedAt)) return null;
    return _updateMessageBody(
      chat,
      row,
      body: edit.body,
      editedAt: edit.editedAt,
    );
  }

  ChatMessage? _updateMessageBody(
    String peerDeviceId,
    ChatMessage original, {
    required String body,
    required DateTime editedAt,
    String? editClock,
    bool saved = false,
  }) {
    final updated = original.copyWith(
      body: body,
      editedAt: editedAt,
      editClock: editClock,
      clearLinkPreview:
          original.linkPreview != null &&
          MessengerController._firstWebLink(body) != original.linkPreview!.url,
    );
    return _publishRevision(peerDeviceId, original, updated, saved: saved)
        ? updated
        : null;
  }

  /// Replace exactly the selected row. A reaction carries a send already
  /// in progress. A body edit supersedes that send.
  bool _publishRevision(
    String peerDeviceId,
    ChatMessage original,
    ChatMessage updated, {
    bool saved = false,
    bool preserveSending = false,
  }) {
    final rows = _snapshot.conversations;
    final index = rows.indexWhere(
      (chat) =>
          chat.kind == ConversationKind.direct &&
          chat.peerDeviceId == peerDeviceId,
    );
    if (index < 0) return false;
    final chat = rows[index];
    final immutable = _hasImmutableHistory(chat);
    final at = _historyIds.indexOf(
      chat.messages,
      original.id,
      immutable: immutable,
    );
    if (at < 0 || !identical(chat.messages[at], original)) return false;
    if (preserveSending) _carrySendingTextRow(original, updated);
    final messages = _OwnedChatHistory(
      List<ChatMessage>.of(chat.messages)..[at] = updated,
    );
    if (immutable) _deliveryCounts.replaced(chat.messages, messages, at);
    final conversations = List<ConversationRecord>.of(rows)
      ..[index] = chat.copyWith(messages: messages);
    _snapshot = _snapshot.copyWith(
      conversations: conversations,
      pendingAckDeliveries: !saved || _pausedSavedIntents == null
          ? null
          : _editedSavedIntents(original, messages),
    );
    _digestCache = null;
    _markConversationMutationForBatch();
    return true;
  }
}
