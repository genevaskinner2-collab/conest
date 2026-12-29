part of 'messenger_controller.dart';

extension _ConversationDeletion on MessengerController {
  // A deletion on a linked sender's wire conversation also applies when
  // its message arrives through this account's mirrored contact chat.
  String _directDeletionKey(
    String chat,
    ContactRecord sender,
    String target, {
    String? account,
  }) => base64Encode(
    dart_crypto.sha256
        .convert(
          utf8.encode(
            jsonEncode([
              'direct-deletion-v1',
              chat,
              sender.deviceId,
              account ?? sender.accountId,
              sender.publicKeyBase64,
              target,
            ]),
          ),
        )
        .bytes,
  );

  bool _directDeleted(String chat, String device, String target) {
    final marks = _snapshot.directDeletionKeys;
    if (marks.isEmpty || chat == identity?.deviceId || target.length > 160) {
      return false;
    }
    final sender = _indexedContactByDeviceId(device);
    if (sender == null || sender.ownDevice || _chatIdFor(sender) != chat) {
      return false;
    }
    if (marks.contains(_directDeletionKey(chat, sender, target))) return true;
    final origins = _snapshot.directDeletionOrigins;
    if (origins.isEmpty || !sender.isLinkedDevice) return false;
    final binding = _originBinding(sender);
    if (binding == null) return false;
    final old = origins[binding];
    if (old == null ||
        old.isEmpty ||
        !marks.contains(
          _directDeletionKey(device, sender, target, account: old),
        )) {
      return false;
    }
    final anchor = _indexedContactByDeviceId(chat);
    return anchor != null &&
        !anchor.isHiddenDevice &&
        anchor.canSendOutbound &&
        !anchor.accountKeysDiffer &&
        anchor.accountId == sender.accountId &&
        anchor.accountKeyBase64 == sender.accountKeyBase64 &&
        !anchor.accountRevokedDeviceIds.contains(device) &&
        !_snapshot.contacts.any(
          (row) =>
              (row.deviceId == device && !identical(row, sender)) ||
              (row.deviceId == chat && !identical(row, anchor)),
        );
  }

  void _rememberDirectDeletion(
    String chat,
    ContactRecord sender,
    String id, {
    required bool early,
  }) {
    final key = _directDeletionKey(chat, sender, id);
    final old = _snapshot.directDeletionKeys;
    if (old.contains(key)) return;
    // A concurrent retry can share this ID with an authenticated early
    // deletion in another chat. Discard only that route's completion.
    // The local row, later attempts and peer-bound receipts remain valid.
    if (early) {
      for (final attempt in _sendingTextRows.values) {
        final row = attempt.current;
        if (row.id == id &&
            row.recipientDeviceId != chat &&
            MessengerController._needsDirectMessageRetry(row) &&
            identical(row, _messageById(row.recipientDeviceId, id))) {
          attempt.remoteDeletionRevision++;
        }
      }
    }
    final next = Set<String>.of(old);
    while (next.length >= VaultSnapshot.directDeletionLimit) {
      next.remove(next.first);
    }
    next.add(key);
    _snapshot = _snapshot.copyWith(
      directDeletionKeys: Set<String>.unmodifiable(next),
    );
  }

  // Reset may still display the retiring profile while it closes files.
  // Hide only the identical old row. Leave transfers, disk and sync work
  // to the reset owner, and never write this change to a replacement vault.
  void _hideRetiringMessage(String chat, ChatMessage row) {
    final source = _snapshot.conversations;
    final index = source.indexWhere(
      (c) => c.kind == ConversationKind.direct && c.peerDeviceId == chat,
    );
    if (index < 0) return;
    final conversation = source[index];
    final messages = conversation.messages;
    final found = messages.indexWhere((held) => identical(held, row));
    if (found < 0) return;
    final next = List<ChatMessage>.of(messages)..removeAt(found);
    _snapshot = _snapshot.copyWith(
      conversations: List<ConversationRecord>.of(source)
        ..[index] = conversation.copyWith(messages: _OwnedChatHistory(next)),
    );
    _digestCache = null;
  }

  Future<void> _handleMessageDelete(
    RelayEnvelope envelope,
    PeerRouteKind ingress,
  ) async {
    final session = _directInboxOwner;
    final profile = _contactApprovalOwner;
    final me = identity;
    final device = envelope.senderDeviceId;
    final sender = _contactByDeviceId(device);
    if (me == null ||
        profile == null ||
        sender == null ||
        !_directInboxCurrent(session, envelope) ||
        !_directSenderCurrent(sender, ingress) ||
        !sender.canSendOutbound ||
        sender.accountId != envelope.senderAccountId ||
        envelope.conversationId != _crypto.conversationIdFor(device)) {
      return;
    }
    final chat = _chatIdFor(sender);
    if (chat == me.deviceId) return;
    final decoded = await _crypto.decryptMessage(
      contact: sender,
      envelope: envelope,
    );
    if (!_directInboxCurrent(session, envelope)) return;
    final data = jsonDecode(decoded);
    if (data is! Map<String, dynamic>) return;
    final id = data['targetMessageId'];
    if (id is! String ||
        id.isEmpty ||
        id.length > 160 ||
        id == envelope.messageId ||
        id.codeUnits.any((unit) => unit < 32 || unit == 127)) {
      return;
    }
    final hook = afterDeleteDecryptionForTesting;
    final before = hook == null ? null : _messageById(chat, id);
    if (hook != null) await hook();
    final live = _contactByDeviceId(device);
    final active = _directInboxCurrent(session, envelope);
    final retiring =
        !active &&
        !_disposed &&
        _contactApprovalResets > 0 &&
        identical(me, identity);
    if ((!active && !retiring) || live == null) return;
    final row = _messageById(chat, id);
    bool matches(ChatMessage candidate) =>
        !candidate.outbound &&
        candidate.senderDeviceId == device &&
        (candidate.conversationId == envelope.conversationId ||
            candidate.conversationId == _crypto.conversationIdFor(chat));
    final decision = planDirectDeletion(
      active: active,
      retiring: retiring,
      senderBound:
          sender.sameRecipientAs(live) &&
          live.canSendOutbound &&
          _chatIdFor(live) == chat &&
          _directSenderCurrent(sender, ingress),
      present: row != null,
      matching:
          row != null &&
          matches(row) &&
          !_conversationFor(
            chat,
          ).messages.any((other) => other.id == id && !matches(other)),
      sameRecord:
          identical(sender, live) &&
          identical(me, identity) &&
          (retiring
              ? identical(before, row)
              : identical(profile, _contactApprovalOwner)),
      linked: live.isHiddenDevice,
    );
    if (decision == DirectDeletion.ignore) return;
    if (decision == DirectDeletion.retire) {
      _hideRetiringMessage(chat, row!);
      return;
    }
    _rememberDirectDeletion(
      chat,
      sender,
      id,
      early: decision == DirectDeletion.remember,
    );
    if (decision == DirectDeletion.remember) {
      _excludePendingHistory(chat, id);
      await _saveSnapshotSilently(notify: false);
      return;
    }
    if (decision == DirectDeletion.withdraw) {
      _withdrawDeletedCopy(me, chat, row!, incoming: true);
    }
    _deleteMessage(chat, id, scoped: true);
    if (_directInboxCurrent(session, envelope)) {
      await _persist('Deleted message removed by ${live.alias}.');
    }
  }

  Future<bool> _sendMessageDeletion({
    required ContactRecord contact,
    required String targetMessageId,
  }) async {
    final live = _contactByDeviceId(contact.deviceId);
    if (_historyInactive ||
        !conestActive ||
        live == null ||
        !contact.sameRecipientAs(live) ||
        !live.canSendOutbound) {
      return false;
    }
    final now = _now().toUtc();
    await _enqueueAndDeliverEnvelope(
      contact: live,
      payload: QueuedEnvelopePayload(
        kind: 'message_delete',
        messageId: _randomId('del'),
        conversationId: _crypto.conversationIdFor(live.deviceId),
        plaintext: jsonEncode({
          'targetMessageId': targetMessageId,
          'deletedAt': now.toIso8601String(),
        }),
        createdAt: now,
      ),
      kind: PendingAckKind.messageDelete,
    );
    return true;
  }
}
