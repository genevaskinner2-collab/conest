part of 'messenger_controller.dart';

typedef _DirectReaction = ({
  String envelopeId,
  ContactRecord sender,
  PeerRouteKind ingress,
  String emoji,
  bool active,
  DateTime changedAt,
});

String _reactionClockKey(String actor, String emoji) => '$actor\u0000$emoji';

extension _ConversationReactions on MessengerController {
  Future<void> _toggleMessageReaction({
    required ContactRecord contact,
    required String messageId,
    required String emoji,
  }) async {
    final owner = _contactApprovalGeneration;
    final now = _now().toUtc();
    if (_disposed || !identical(owner, _contactApprovalGeneration)) return;
    final symbol = emoji.trim();
    final me = _requireIdentity();
    final peer = contact.deviceId;
    final row = _messageById(peer, messageId);
    final key = _reactionClockKey(me.deviceId, symbol);
    final step = reactionChange(
      local: true,
      present: row != null,
      deleted: row?.deleted ?? false,
      blocked:
          row?.state == DeliveryState.pending ||
          row?.state == DeliveryState.canceled,
      active: row?.reactions[symbol]?.contains(me.deviceId) ?? false,
      bound: messageId.isNotEmpty,
      emoji: symbol,
      previous: row?.reactionClocks[key],
      offered: now,
    );
    if (step.action == ReactionAction.invalid) {
      throw ArgumentError('Reaction must be between 1 and 32 characters.');
    }
    if (row == null ||
        (step.action != ReactionAction.add &&
            step.action != ReactionAction.remove)) {
      throw ArgumentError('Message is pending or no longer available.');
    }
    final active = step.action == ReactionAction.add;
    final changed = _reactedRow(row, me.deviceId, symbol, active, step.at);
    if (!_publishRevision(peer, row, changed, preserveSending: true)) return;
    await _persist('Reaction updated locally.');
    if (peer == me.deviceId ||
        _disposed ||
        !identical(owner, _contactApprovalGeneration)) {
      return;
    }
    final payload = QueuedEnvelopePayload(
      kind: 'message_reaction',
      messageId: _randomId('reaction'),
      conversationId: _crypto.conversationIdFor(peer),
      plaintext: jsonEncode({
        'targetMessageId': messageId,
        'emoji': symbol,
        'active': active,
        'changedAt': step.at.toIso8601String(),
      }),
      createdAt: _now().toUtc(),
    );
    final current = _outgoingReactionCurrent(contact, payload);
    if (!identical(owner, _contactApprovalGeneration) || !current()) return;
    await _enqueueAndDeliverEnvelope(
      contact: contact,
      payload: payload,
      kind: PendingAckKind.messageReaction,
      editCurrent: current,
    );
    if (!_disposed && identical(owner, _contactApprovalGeneration)) {
      await _persist('Reaction queued to ${contact.alias}.');
    }
  }

  /// A delayed toggle cannot reassert an earlier reaction after a second
  /// tap, even if the first envelope was still being encrypted.
  bool Function() _outgoingReactionCurrent(
    ContactRecord contact,
    QueuedEnvelopePayload payload,
  ) {
    final owner = _contactApprovalGeneration;
    final actor = identity?.deviceId;
    final peer = contact.deviceId;
    if (actor == null ||
        payload.kind != 'message_reaction' ||
        payload.conversationId != _crypto.conversationIdFor(peer)) {
      return () => false;
    }
    final Object? data;
    try {
      data = jsonDecode(payload.plaintext);
    } on FormatException {
      return () => false;
    }
    if (data is! Map<String, dynamic>) return () => false;
    final id = data['targetMessageId'];
    final emoji = data['emoji'];
    final active = data['active'];
    final stamp = data['changedAt'];
    final at = stamp is String ? DateTime.tryParse(stamp) : null;
    if (id is! String || emoji is! String || active is! bool || at == null) {
      return () => false;
    }
    final key = _reactionClockKey(actor, emoji);
    return () {
      if (_disposed || !identical(owner, _contactApprovalGeneration)) {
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
      final row = _messageById(peer, id);
      return row != null &&
          !row.deleted &&
          (row.reactionClocks[key]?.isAtSameMomentAs(at) ?? false) &&
          (row.reactions[emoji]?.contains(actor) ?? false) == active;
    };
  }

  Future<bool> _handleMessageReaction(
    RelayEnvelope envelope,
    PeerRouteKind ingress,
  ) async {
    final owner = _directInboxOwner;
    final sender = _contactByDeviceId(envelope.senderDeviceId);
    if (sender == null || sender.accountId != envelope.senderAccountId) {
      return true;
    }
    final decoded = await _crypto.decryptMessage(
      contact: sender,
      envelope: envelope,
    );
    if (!_directInboxCurrent(owner, envelope) ||
        !_directSenderCurrent(sender, ingress)) {
      return false;
    }
    if (envelope.conversationId != _crypto.conversationIdFor(sender.deviceId)) {
      return true;
    }
    final data = jsonDecode(decoded);
    if (data is! Map<String, dynamic>) return true;
    final id = data['targetMessageId'];
    final symbol = data['emoji'];
    final active = data['active'];
    if (id is! String || id.isEmpty || symbol is! String || active is! bool) {
      return true;
    }
    final stamp = data['changedAt'];
    final change = (
      envelopeId: envelope.messageId,
      sender: sender,
      ingress: ingress,
      emoji: symbol.trim(),
      active: active,
      changedAt:
          (stamp is String ? DateTime.tryParse(stamp) : null)?.toUtc() ??
          envelope.createdAt.toUtc(),
    );
    final chat = _chatIdFor(sender);
    final row = _messageById(chat, id);
    final action = _remoteReaction(row, change);
    if (action == ReactionAction.hold) {
      if (_locallyDeletedMessageIds.contains(id) ||
          _directDeleted(chat, sender.deviceId, id)) {
        return true;
      }
      _deferredDirectReactions.remember(
        chat,
        id,
        sender.deviceId,
        change.emoji,
        change.changedAt,
        change,
      );
      return false;
    }
    if (row == null ||
        (action != ReactionAction.add && action != ReactionAction.remove)) {
      return true;
    }
    final updated = _reactedRow(
      row,
      sender.deviceId,
      change.emoji,
      active,
      change.changedAt,
    );
    if (!_publishRevision(chat, row, updated, preserveSending: true)) {
      return false;
    }
    await _persist('Applied a reaction from ${sender.alias}.');
    return _directInboxCurrent(owner, envelope);
  }

  ReactionAction _remoteReaction(ChatMessage? row, _DirectReaction change) =>
      reactionChange(
        local: false,
        present: row != null,
        deleted: row?.deleted ?? false,
        blocked: false,
        active: change.active,
        bound: true,
        emoji: change.emoji,
        previous:
            row?.reactionClocks[_reactionClockKey(
              change.sender.deviceId,
              change.emoji,
            )],
        offered: change.changedAt,
      ).action;

  Future<void> _applyDeferredDirectReactions(String chat, String id) async {
    final held = _deferredDirectReactions.take(chat, id);
    if (held.isEmpty) return;
    final original = _messageById(chat, id);
    if (original == null) return;
    var row = original;
    for (final change in held) {
      if (!_directSenderCurrent(change.sender, change.ingress) ||
          _chatIdFor(change.sender) != chat) {
        continue;
      }
      final action = _remoteReaction(row, change);
      if (action == ReactionAction.add || action == ReactionAction.remove) {
        row = _reactedRow(
          row,
          change.sender.deviceId,
          change.emoji,
          change.active,
          change.changedAt,
        );
      }
      _markSeen(change.envelopeId);
    }
    if (!identical(original, row) &&
        _publishRevision(chat, original, row, preserveSending: true)) {
      await _persist('Applied deferred direct reactions.');
    }
  }

  ChatMessage _reactedRow(
    ChatMessage row,
    String actor,
    String emoji,
    bool active,
    DateTime at,
  ) {
    final reactions = Map<String, Set<String>>.of(row.reactions);
    final users = Set<String>.of(reactions[emoji] ?? const {});
    if (active) {
      users.add(actor);
    } else {
      users.remove(actor);
    }
    if (users.isEmpty) {
      reactions.remove(emoji);
    } else {
      reactions[emoji] = users;
    }
    return row.copyWith(
      reactions: reactions,
      reactionClocks: {
        ...row.reactionClocks,
        _reactionClockKey(actor, emoji): at,
      },
    );
  }
}
