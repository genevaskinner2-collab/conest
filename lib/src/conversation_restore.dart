part of 'messenger_controller.dart';

// Bound to the exact immutable rows. The startup cache sweep can reuse
// their file subset without walking every message or losing duplicate IDs.
final _startupAttachmentRows = Expando<List<ChatMessage>>();

extension _ConversationRestore on MessengerController {
  void _restoreConversationRows() {
    final owner = appModeOwner;
    final source = _snapshot;
    final now = _now();
    if (owner == null ||
        !identical(owner, appModeOwner) ||
        !identical(source, _snapshot)) {
      return;
    }
    final original = source.conversations;
    List<ConversationRecord>? conversations;
    for (final (index, chat) in original.indexed) {
      final rows = chat.messages;
      final read = chat.lastReadAt;
      final mark = read != null && read.isAfter(now)
          ? adjustReadClock(ReadClock.restoreMark, read, now)
          : null;
      List<ChatMessage>? files;
      List<ChatMessage>? corrected;
      List<(int, LegacyTransfer)>? controls;
      for (var i = 0; i < rows.length; i++) {
        final row = rows[i];
        if (row.attachment != null) (files ??= []).add(row);
        if (row.legacyTransferControl) {
          (corrected ??= List<ChatMessage>.of(rows))[i] = row.copyWith(
            legacyTransferControl: false,
          );
        }
        if (row.outbound) continue;
        if (row.arrivedAt.isAfter(now)) {
          final arrival = adjustReadClock(
            ReadClock.restoreArrival,
            read,
            row.arrivedAt,
            edge: now,
          );
          if (arrival != null) {
            (corrected ??= List<ChatMessage>.of(rows))[i] = row.copyWith(
              receivedAt: arrival,
              legacyTransferControl: false,
            );
          }
        }
        if (row.receivedAt == null && row.id.startsWith('ap')) {
          final control = legacyControl(row.id, row.body);
          if (control != null) (controls ??= []).add((i, control));
        }
      }
      if (controls != null && files != null) {
        final attachments = <String, ChatMessage?>{};
        for (final message in files) {
          final id = message.attachment!.id;
          attachments[id] = attachments.containsKey(id) ? null : message;
        }
        for (final (i, control) in controls) {
          final file = attachments[control.attachment];
          if (file == null ||
              !_legacyTransferRow(chat, rows[i], file, control)) {
            continue;
          }
          // The old vault has no authenticated kind field. Leave the
          // complete original row in place, including its legacy clock.
          (corrected ??= List<ChatMessage>.of(rows))[i] = rows[i].copyWith(
            legacyTransferControl: true,
          );
        }
      }
      final immutable = _hasImmutableHistory(chat);
      final updated = corrected == null
          ? null
          : immutable
          ? _OwnedChatHistory(corrected)
          : corrected;
      if (immutable) {
        _startupAttachmentRows[updated ?? rows] = files ?? const [];
      }
      if (mark == null && updated == null) continue;
      conversations ??= List<ConversationRecord>.of(original);
      conversations[index] = chat.copyWith(lastReadAt: mark, messages: updated);
    }
    if (conversations != null &&
        identical(owner, appModeOwner) &&
        identical(source, _snapshot)) {
      _snapshot = source.copyWith(conversations: conversations);
    }
  }

  bool _legacyTransferRow(
    ConversationRecord chat,
    ChatMessage row,
    ChatMessage file,
    LegacyTransfer control,
  ) {
    final me = identity;
    final peer = _indexedContactByDeviceId(chat.peerDeviceId);
    if (me == null || peer == null) return false;
    final attachment = file.attachment!;
    bool fromPeer(ChatMessage message) =>
        message.senderDeviceId == peer.deviceId &&
        message.recipientDeviceId == me.deviceId;
    final fileMatches = file.outbound
        ? file.senderDeviceId == me.deviceId &&
              file.recipientDeviceId == peer.deviceId
        : fromPeer(file);
    return suppressLegacyControl(
      control,
      direct:
          chat.kind == ConversationKind.direct &&
          chat.id == row.conversationId &&
          chat.id == _crypto.conversationIdFor(peer.deviceId),
      paired: peer.canSendOutbound && peer.replacedByDeviceId == null,
      own:
          peer.ownDevice ||
          peer.isHiddenDevice ||
          peer.accountId == me.accountId ||
          peer.deviceId == me.deviceId,
      incoming:
          !row.outbound &&
          fromPeer(row) &&
          row.state == DeliveryState.delivered,
      seen:
          _seenEnvelopeIdSet.contains(row.id) &&
          !_snapshot.seenMessageDigests.containsKey(row.id),
      plain:
          !row.untrusted &&
          !row.deleted &&
          row.receivedAt == null &&
          row.editedAt == null &&
          row.attachment == null &&
          row.groupFile == null &&
          row.albumId == null &&
          row.linkPreview == null &&
          row.poll == null &&
          row.pollVote == null &&
          row.reactions.isEmpty &&
          row.routeTrace.isEmpty &&
          row.route == null &&
          row.replyToMessageId == null &&
          row.replySnippet == null &&
          row.senderDisplayName == null,
      legacyFile:
          fileMatches &&
          !file.deleted &&
          file.conversationId == chat.id &&
          attachment.protocolVersion == 1 &&
          attachment.id == control.attachment,
      sendingFile: file.outbound,
      blocks: attachment.chunkHashes.length,
    );
  }

  /// Imported history starts read, but cannot move the watermark past
  /// messages that arrived unread on this device.
  void _markHistoryRead(String chat, List<ChatMessage> imported) {
    final me = identity;
    if (me == null || imported.isEmpty) return;
    final original = _snapshot.conversations;
    final group = chat.startsWith('group:');
    final target = group
        ? chat.substring(6)
        : chat == 'saved'
        ? me.deviceId
        : chat;
    final index = original.indexWhere(
      (c) => group
          ? c.kind == ConversationKind.group && c.id == target
          : c.kind == ConversationKind.direct && c.peerDeviceId == target,
    );
    if (index < 0) return;
    final conversation = original[index];
    var newest = imported.first.arrivedAt;
    for (final row in imported) {
      if (row.arrivedAt.isAfter(newest)) newest = row.arrivedAt;
    }
    final read = conversation.lastReadAt;
    if (read != null && !read.isBefore(newest)) return;
    final ids = {for (final row in imported) row.id};
    DateTime? firstUnread;
    for (final row in conversation.messages) {
      if (row.outbound ||
          row.arrivedAt.isAfter(newest) ||
          (firstUnread != null && !row.arrivedAt.isBefore(firstUnread)) ||
          ids.contains(row.id) ||
          !_isUnreadMessageInConversation(conversation, row)) {
        continue;
      }
      firstUnread = row.arrivedAt;
    }
    final mark = adjustReadClock(
      ReadClock.importHistory,
      read,
      newest,
      edge: firstUnread,
    );
    if (mark == null || !identical(original, _snapshot.conversations)) return;
    _snapshot = _snapshot.copyWith(
      conversations: List<ConversationRecord>.of(original)
        ..[index] = conversation.copyWith(lastReadAt: mark),
    );
  }
}
