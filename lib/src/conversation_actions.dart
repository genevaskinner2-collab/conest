part of 'messenger_controller.dart';

/// Capture the rows displayed when the album menu was opened. A remote
/// album tag alone cannot identify a conversation, author or visible run.
final class AlbumSelection {
  AlbumSelection(
    MessengerController controller, {
    required String chatId,
    required bool group,
    required List<ChatMessage> members,
  }) : this._(
         controller,
         group ? ConversationKind.group : ConversationKind.direct,
         chatId,
         members,
       );

  AlbumSelection._(
    MessengerController controller,
    this._kind,
    this._peer,
    List<ChatMessage> members,
  ) : _owner = controller.appModeOwner,
      _members = List.unmodifiable(members);

  final Object? _owner;
  final ConversationKind _kind;
  final String _peer;
  final List<ChatMessage> _members;
}

extension _ConversationActions on MessengerController {
  PlainMatrixAction _matrixAction(
    PlainMatrixStage stage,
    ChatMessage row, {
    required bool owned,
    required bool linked,
    required bool unchanged,
  }) => plainMatrixAction(
    stage,
    _receiptState(row.state),
    owned: owned,
    linked: linked,
    text:
        row.outbound &&
        !row.deleted &&
        row.attachment == null &&
        row.body.trim().isNotEmpty,
    busy: _plainMatrixInFlight.contains(row.id),
    plain: row.route == MessageRoute.plainMatrix,
    unchanged: unchanged,
  );

  bool _canSendPlainMatrix(String id, ChatMessage message) =>
      _matrixAction(
        PlainMatrixStage.offer,
        message,
        owned: !_disposed && _contactByDeviceId(id)?.canSendOutbound == true,
        linked:
            _matrixClient?.sessionIncarnation != null &&
            conestActive &&
            matrixUserIdFor(id) != null,
        unchanged: true,
      ) ==
      PlainMatrixAction.claim;

  Future<void> _sendPlainMatrix(ContactRecord contact, String messageId) async {
    final owner = _directInboxOwner;
    final id = contact.deviceId;
    final client = _matrixClient;
    final session = client?.sessionIncarnation;
    final message = _messageById(id, messageId);
    final peer = _contactByDeviceId(id);
    final userId = matrixUserIdFor(id);
    if (client == null ||
        session == null ||
        peer == null ||
        userId == null ||
        !contact.sameRecipientAs(peer) ||
        message == null ||
        !_canSendPlainMatrix(id, message)) {
      throw StateError('This message cannot be sent through Matrix.');
    }

    bool active() => !_disposed && identical(owner, _directInboxOwner);
    ChatMessage? claimed() {
      if (!active()) return null;
      final live = _contactByDeviceId(id);
      if (live == null || !peer.sameRecipientAs(live)) return null;
      final row = _messageById(id, messageId);
      return row != null &&
              row.senderDeviceId == message.senderDeviceId &&
              row.recipientDeviceId == message.recipientDeviceId &&
              row.createdAt == message.createdAt
          ? row
          : null;
    }

    PlainMatrixAction decide(PlainMatrixStage stage, ChatMessage row) =>
        _matrixAction(
          stage,
          row,
          owned: active(),
          linked:
              conestActive &&
              identical(_matrixClient, client) &&
              identical(session, client.sessionIncarnation) &&
              _contactByDeviceId(id)?.canSendOutbound == true &&
              matrixUserIdFor(id) == userId,
          unchanged:
              row.body == message.body && row.editedAt == message.editedAt,
        );

    void checkHandoff() {
      final row = claimed();
      if (row == null ||
          decide(PlainMatrixStage.handoff, row) != PlainMatrixAction.dispatch) {
        throw StateError('The message or the Matrix account changed.');
      }
    }

    _plainMatrixInFlight.add(messageId);
    try {
      try {
        // Retire Conest retries before either call can leave this device.
        _clearOutboundAttempt(id, messageId);
        _upsertMessage(id, message.copyWith(route: MessageRoute.plainMatrix));
        notifyListeners();
        checkHandoff();
        final handoff = await client.prepareDirectHandoff(userId);
        checkHandoff();
        await handoff.send(message.body);
      } catch (_) {
        final row = claimed();
        if (row != null &&
            decide(PlainMatrixStage.failed, row) == PlainMatrixAction.release) {
          _upsertMessage(id, row.copyWith(clearRoute: true));
          notifyListeners();
        }
        rethrow;
      }
      if (!active()) return;
      final row = claimed();
      if (row == null) return;
      final action = decide(PlainMatrixStage.complete, row);
      if (action != PlainMatrixAction.relayed &&
          action != PlainMatrixAction.retain) {
        return;
      }
      _upsertMessage(
        id,
        row.copyWith(
          state: action == PlainMatrixAction.relayed
              ? DeliveryState.relayed
              : null,
          route: MessageRoute.plainMatrix,
          transportKind: TransportKind.matrix,
          transportPath: TransportPathKind.relayed,
          transportDetail: 'Matrix direct chat with $userId',
        ),
      );
      if (active()) {
        await _persist('Sent to ${contact.alias} as a plain Matrix message.');
      }
    } finally {
      if (active()) _plainMatrixInFlight.remove(messageId);
    }
  }

  // Compatibility with callers that predate a selection. Reject an
  // ambiguous tag before staging a deletion or canceling any transfer.
  AlbumSelection? _albumByTag(String tag) {
    ConversationRecord? source;
    final members = <ChatMessage>[];
    for (final chat in _snapshot.conversations) {
      for (final row in chat.messages) {
        if (row.albumId != tag) continue;
        source ??= chat;
        if (!identical(source, chat)) return null;
        members.add(row);
      }
    }
    if (source == null) return null;
    return AlbumSelection._(this, source.kind, source.peerDeviceId, members);
  }

  /// Resolve only the requested chat. A complete immutable ordinal table
  /// avoids reading unrelated rows. Otherwise keep just the selected IDs.
  List<AlbumAction>? _albumPlan(
    AlbumSelection scope,
    List<ChatMessage> request,
    String tag,
    AlbumRoute route, {
    required bool cancel,
  }) {
    final chat = _snapshot.conversations
        .where((c) => c.kind == scope._kind && c.peerDeviceId == scope._peer)
        .singleOrNull;
    if (chat == null) return null;
    final rows = chat.messages;
    final slots = {for (final row in request) row.id: -1};
    if (slots.length != request.length || slots.containsKey('')) return null;
    if (_hasImmutableHistory(chat) && _historyIds.hasCompleteOrdinals(rows)) {
      for (final key in slots.keys) {
        slots[key] =
            _historyIds.uniqueOrdinal(rows, key, immutable: true) ?? -1;
      }
    } else {
      for (var i = 0; i < rows.length; i++) {
        final key = rows[i].id;
        final prior = slots[key];
        if (prior != null) slots[key] = prior == -1 ? i : -2;
      }
    }
    final author = scope._members.first.senderDeviceId;
    final device = identity?.deviceId;
    return albumActions(
      route,
      cancel: cancel,
      length: request.length,
      claim: (index) {
        final before = request[index];
        final slot = slots[before.id]!;
        final live = slot < 0 ? null : rows[slot];
        final file = live?.attachment;
        final original = before.attachment;
        return albumClaim(
          tag: before.albumId == tag && live?.albumId == tag,
          author:
              before.senderDeviceId == author && live?.senderDeviceId == author,
          unique: slot >= 0,
          original:
              live != null &&
              !before.deleted &&
              !live.deleted &&
              live.outbound == before.outbound &&
              live.conversationId == before.conversationId &&
              live.recipientDeviceId == before.recipientDeviceId &&
              live.createdAt == before.createdAt &&
              file?.id == original?.id &&
              file?.createdAt == original?.createdAt &&
              file?.encryptionKeyBase64 == original?.encryptionKeyBase64 &&
              file?.noncePrefixBase64 == original?.noncePrefixBase64,
          file: file != null,
          outbound: live?.outbound ?? false,
          sender: author == device && live?.recipientDeviceId == scope._peer,
          pending: live?.state == DeliveryState.pending,
          inFlight: live?.state.awaitsRecipientAck ?? false,
        );
      },
    );
  }

  Future<void> _deleteAlbum(String tag, {AlbumSelection? selection}) =>
      _changeAlbum(tag, selection, cancel: false);

  Future<void> _cancelAlbum(String tag, {AlbumSelection? selection}) =>
      _changeAlbum(tag, selection, cancel: true);

  Future<void> _changeAlbum(
    String tag,
    AlbumSelection? selection, {
    required bool cancel,
  }) async {
    if (_disposed || tag.isEmpty) return;
    final scope = selection ?? _albumByTag(tag);
    if (scope == null || scope._owner == null || scope._members.isEmpty) return;
    final generation = _directInboxOwner;
    final owner = identity;
    final id = scope._peer;
    final direct = scope._kind == ConversationKind.direct;
    final saved = direct && id == owner?.deviceId;
    final contact = direct && !saved ? _contactByDeviceId(id) : null;
    final route = saved
        ? AlbumRoute.saved
        : contact != null
        ? AlbumRoute.peer
        : AlbumRoute.local;
    bool active() {
      if (!identical(generation, _directInboxOwner) ||
          !identical(scope._owner, appModeOwner)) {
        return false;
      }
      if (saved) return identical(owner, identity);
      if (!direct) return true;
      final live = _contactByDeviceId(id);
      return live == null
          ? contact == null
          : contact?.sameRecipientAs(live) == true;
    }

    if (!active()) return;
    final members = scope._members;
    final plan = _albumPlan(scope, members, tag, route, cancel: cancel);
    if (plan == null) return;
    if (saved && !cancel) {
      _vaultStore.stageSavedDeletion(
        owner!,
        members.map((row) => row.id),
        validateOnly: true,
      );
    }
    AlbumAction? recheck(ChatMessage row) =>
        _albumPlan(scope, [row], tag, route, cancel: cancel)?.single;
    var dirty = false;
    for (var i = 0; i < members.length; i++) {
      if (plan[i] == AlbumAction.skip) continue;
      if (!active()) return;
      final row = members[i];
      final action = i == 0 && !saved ? plan[i] : recheck(row);
      switch (action) {
        case null || AlbumAction.invalid || AlbumAction.skip:
          continue;
        case AlbumAction.local:
          _deleteMessage(id, row.id, kind: scope._kind);
          dirty = true;
        case AlbumAction.saved:
          await deleteMessage(
            contact: savedMessagesContact!,
            messageId: row.id,
          );
        case AlbumAction.peer:
          try {
            await deleteMessage(contact: contact!, messageId: row.id);
          } catch (_) {
            if (active() && recheck(row) == AlbumAction.peer) {
              _deleteMessage(id, row.id);
              dirty = true;
            }
          }
        case AlbumAction.cancelPending || AlbumAction.cancelActive:
          try {
            if (action == AlbumAction.cancelPending) {
              await cancelPendingMessage(contact: contact!, messageId: row.id);
              continue;
            }
            final attachment = row.attachment!.id;
            unawaited(_sendAttachmentCancel(contact!, attachment));
            _dropLeftBlobs(attachment);
            _clearOutboundAttempt(id, row.id);
            _outboundRetryTimers.remove(attachment)?.cancel();
            _closeRemovedOutbound(attachment);
            _clearActiveOutbound(id, attachment);
            _outboundQueueByContact[id]?.remove(attachment);
            _updateMessageState(id, row.id, DeliveryState.canceled);
            dirty = true;
            _pumpOutboundQueue(contact);
          } catch (_) {
            // A transfer can complete while earlier members are canceled.
          }
      }
    }
    if (dirty && active()) await _saveSnapshotSilently(retryOnFlush: true);
  }

  Future<void> _deleteForContact({
    required ContactRecord contact,
    required String messageId,
  }) async {
    if (_disposed) return;
    final generation = _directInboxOwner;
    final profile = _contactApprovalOwner;
    final owner = identity;
    final message = _messageById(contact.deviceId, messageId);
    if (message == null) {
      throw ArgumentError('Message not found.');
    }
    if (owner != null && contact.deviceId == owner.deviceId) {
      _vaultStore.stageSavedDeletion(owner, [messageId]);
    }
    final attachmentId = message.attachment?.id;
    // _deleteMessage retires both transfer directions before cleanup.
    _clearOutboundAttempt(contact.deviceId, messageId);
    if (profile != null &&
        identical(profile, _contactApprovalOwner) &&
        owner != null &&
        identical(owner, identity)) {
      _withdrawDeletedCopy(owner, contact.deviceId, message, incoming: false);
    }
    _deleteMessage(contact.deviceId, messageId);
    bool active() => !_disposed && identical(generation, _directInboxOwner);
    if (!active()) return;
    await _persist('Message deleted locally.');
    if (!active() || contact.deviceId == owner?.deviceId) return;
    final live = _contactByDeviceId(contact.deviceId);
    if (live == null ||
        !contact.sameRecipientAs(live) ||
        _messageById(contact.deviceId, messageId) != null) {
      return;
    }

    // nightly.12: send attachment_cancel whenever the deleted message
    // carries an attachment, regardless of direction. Pre-nightly.12
    // this only fired for OUTBOUND messages, so receiver-side deletes
    // of an in-flight transfer never told the sender to stop pushing
    // chunks. Now both directions notify the peer; the outbox makes the
    // notification at-least-once.
    if (attachmentId != null) {
      unawaited(_sendAttachmentCancel(live, attachmentId));
    }
    if (!message.outbound || message.state == DeliveryState.pending) {
      return;
    }
    final sent = await _sendMessageDeletion(
      contact: live,
      targetMessageId: messageId,
    );
    if (!active()) return;
    await _persist(
      sent
          ? 'Message deleted here and deletion was sent to ${contact.alias}.'
          : 'Message deleted here. Remote deletion could not be sent yet.',
    );
  }
}
