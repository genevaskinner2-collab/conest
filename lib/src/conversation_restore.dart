part of 'messenger_controller.dart';

// Bound to the exact immutable rows. The startup cache sweep can reuse
// their file subset without walking every message or losing duplicate IDs.
final _startupAttachmentRows = Expando<List<ChatMessage>>();

final class _ImportedChatHistory extends _OwnedChatHistory {
  _ImportedChatHistory(this.batch) : super(batch.rows);
  final HistoryImport<ChatMessage> batch;
}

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
      List<int>? files;
      List<int>? positions;
      Map<int, LegacyTransfer>? controls;
      for (var i = 0; i < rows.length; i++) {
        final row = rows[i];
        if (row.attachment != null) (files ??= []).add(i);
        final control =
            !row.outbound && row.receivedAt == null && row.id.startsWith('ap')
            ? legacyControl(row.id, row.body)
            : null;
        if (control != null) (controls ??= {})[i] = control;
        if (control != null ||
            row.legacyTransferControl ||
            (!row.outbound && row.arrivedAt.isAfter(now))) {
          (positions ??= []).add(i);
        }
      }
      final immutable = _hasImmutableHistory(chat);
      final updated = positions == null
          ? null
          : _repairHistory(chat, positions, controls, files, now, immutable);
      if (immutable) {
        final current = updated ?? rows;
        _startupAttachmentRows[current] = files == null
            ? const []
            : [for (final i in files) current[i]];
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

  List<ChatMessage>? _repairHistory(
    ConversationRecord chat,
    List<int> positions,
    Map<int, LegacyTransfer>? controls,
    List<int>? files,
    DateTime now,
    bool immutable,
  ) {
    final rows = chat.messages;
    final me = identity;
    final peer = controls == null || files == null || me == null
        ? null
        : _indexedContactByDeviceId(chat.peerDeviceId);
    final direct =
        peer != null &&
        chat.kind == ConversationKind.direct &&
        chat.id == _crypto.conversationIdFor(peer.deviceId);
    bool fromPeer(ChatMessage message) =>
        message.senderDeviceId == peer?.deviceId &&
        message.recipientDeviceId == me?.deviceId;
    List<ChatMessage>? corrected;
    restoreConversationRows<ChatMessage>(
      rows,
      positions,
      controls: peer == null ? null : controls,
      files: files,
      read: chat.lastReadAt,
      now: now,
      metadata: (row) => (
        arrival: row.arrivedAt,
        outbound: row.outbound,
        legacy: row.legacyTransferControl,
      ),
      fileId: (file) => file.attachment!.id,
      transfer: (file) {
        final attachment = file.attachment!;
        final matches = file.outbound
            ? file.senderDeviceId == me?.deviceId &&
                  file.recipientDeviceId == peer?.deviceId
            : fromPeer(file);
        return (
          legacy:
              matches &&
              !file.deleted &&
              file.conversationId == chat.id &&
              attachment.protocolVersion == 1,
          sending: file.outbound,
          blocks: attachment.chunkHashes.length,
        );
      },
      proof: (row) => (
        direct: direct && chat.id == row.conversationId,
        paired:
            peer != null &&
            peer.canSendOutbound &&
            peer.replacedByDeviceId == null,
        own:
            peer == null ||
            peer.ownDevice ||
            peer.isHiddenDevice ||
            peer.accountId == me?.accountId ||
            peer.deviceId == me?.deviceId,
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
      ),
      change: (index, arrival, hidden) {
        // This is a local display bit. A historical control retains the
        // original row's payload and legacy clock, even after rollback.
        (corrected ??= List<ChatMessage>.of(rows))[index] = rows[index]
            .copyWith(receivedAt: arrival, legacyTransferControl: hidden);
      },
    );
    final next = corrected;
    return next != null && immutable ? _OwnedChatHistory(next) : next;
  }

  /// Called only after checking every incoming ID against the held history
  /// and rejecting duplicates within the page.
  _OwnedChatHistory _appendImportedRows(
    ConversationRecord? previous,
    List<ChatMessage> held,
    List<ChatMessage> imported,
  ) {
    final immutable =
        previous != null &&
        identical(previous.messages, held) &&
        _hasImmutableHistory(previous);
    final batch = HistoryImport<ChatMessage>(
      held is _OwnedChatHistory ? held._rows : held,
      imported,
      owner: _directInboxOwner,
      immutable: immutable,
      previous: held is _ImportedChatHistory ? held.batch : null,
    );
    final next = _ImportedChatHistory(batch);
    if (immutable) {
      _historyIds.appended(held, next, count: imported.length);
      _deliveryCounts.appendedBatch(held, next, imported);
    }
    return next;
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
    final rows = conversation.messages;
    final owner = _directInboxOwner;
    final mark = HistoryImport.mark<ChatMessage>(
      rows is _OwnedChatHistory ? rows._rows : rows,
      imported,
      appended: rows is _ImportedChatHistory ? rows.batch : null,
      owner: owner,
      read: conversation.lastReadAt,
      arrival: (row) => row.arrivedAt,
      id: (row) => row.id,
      outbound: (row) => row.outbound,
      visible: MessengerController._isRenderableMessage,
    );
    if (mark == null ||
        _disposed ||
        !identical(owner, _directInboxOwner) ||
        !identical(original, _snapshot.conversations)) {
      return;
    }
    _snapshot = _snapshot.copyWith(
      conversations: List<ConversationRecord>.of(original)
        ..[index] = conversation.copyWith(lastReadAt: mark),
    );
  }
}
